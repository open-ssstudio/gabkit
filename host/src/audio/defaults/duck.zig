//! The built-in ducker: a sidechain compressor in its simplest useful form. When the key bus (another bus's signal before
//! its inserts) is louder than `threshold_db`, the bus the insert sits on is turned down by `depth_db`; when the key
//! falls quiet it comes back. Use it to duck music under voice or UI.
//!
//!     var duck = audio.defaults.duck.Instance.init(.{ .threshold_db = -40, .depth_db = 12, .attack_ms = 20, .release_ms = 600 });
//!     const id = try mixer.addInsert(music_bus, duck.insert(), .{ .key_bus = voice_bus });
//!
//! The reduction moves linearly in dB: it covers the whole `depth_db` in exactly `attack_ms` going down and `release_ms`
//! coming back (a smaller depth takes proportionally less). The key counts as loud while any 16-frame block of the last
//! `hold_ms` had a peak above the threshold, so the release starts `hold_ms` after the key signal ends (the hold also keeps
//! a bass note's zero crossings from letting go). Detection and gain are refreshed every 16 frames (0.33 ms). An insert
//! added without a key bus never ducks. It imports only the public insert API.
const std = @import("std");
const insert = @import("../insert.zig");

pub const Frame = insert.Frame;

pub const Settings = struct {
    /// Key level (peak, in dB below full scale) above which the bus is ducked.
    threshold_db: f32 = -30,
    /// How far the bus is turned down while the key is loud, in dB (a positive number).
    depth_db: f32 = 12,
    /// Time to reach the full depth, in ms (0: at once).
    attack_ms: f32 = 10,
    /// Time to return from the full depth, in ms (0: at once).
    release_ms: f32 = 300,
    /// How long the key must stay below the threshold before the release starts, in ms.
    hold_ms: f32 = 10,
};

pub const State = struct {
    /// Frames left of the hold after the last block whose peak was above the threshold.
    hold_left: f32 = 0,
    /// The current reduction in dB, 0 to `depth_db`.
    reduction_db: f32 = 0,
    /// The gain applied at the end of the previous block.
    gain: f32 = 1,
};

/// An instance to add to a bus: `Instance.init(settings)`, `.set(.depth_db, db)`, `.insert()`.
pub const Instance = insert.Bound(@This());

const block = 16;

fn clampFinite(value: f32, low: f32, high: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, low, high) else fallback;
}

fn dbToLinear(db: f32) f32 {
    return @exp(db * (@log(10.0) / 20.0));
}

pub fn process(state: *State, settings: Settings, frames: []Frame, info: *const insert.Info) void {
    const rate = info.sample_rate;
    const threshold = dbToLinear(clampFinite(settings.threshold_db, -120, 0, -30));
    const depth = clampFinite(settings.depth_db, 0, 96, 12);
    const attack_ms = clampFinite(settings.attack_ms, 0, 60_000, 10);
    const release_ms = clampFinite(settings.release_ms, 0, 60_000, 300);
    // dB per frame; a zero time moves the whole depth in one block.
    const attack_step: f32 = if (attack_ms == 0) depth else depth * 1000 / (attack_ms * rate);
    const release_step: f32 = if (release_ms == 0) depth else depth * 1000 / (release_ms * rate);
    const hold_frames = clampFinite(settings.hold_ms, 0, 60_000, 10) * rate / 1000;

    var start: usize = 0;
    while (start < frames.len) : (start += block) {
        const part = frames[start..@min(start + block, frames.len)];
        const n: f32 = @floatFromInt(part.len);
        var peak: f32 = 0;
        if (info.key) |key| {
            const end = @min(start + block, key.frames.len);
            if (start < end) {
                for (key.frames[start..end]) |f| peak = @max(peak, @max(@abs(f[0]), @abs(f[1])));
                peak *= key.gain;
            }
        }
        if (!std.math.isFinite(peak)) peak = 0;
        state.hold_left = if (peak > threshold) hold_frames + n else @max(0, state.hold_left - n);

        const target: f32 = if (state.hold_left > 0) depth else 0;
        if (target > state.reduction_db) {
            state.reduction_db = @min(target, state.reduction_db + attack_step * n);
        } else {
            state.reduction_db = @max(target, state.reduction_db - release_step * n);
        }
        const next = dbToLinear(-state.reduction_db);
        const step = (next - state.gain) / n;
        var g = state.gain;
        for (part) |*frame| {
            g += step;
            frame[0] *= g;
            frame[1] *= g;
        }
        state.gain = next;
    }
}

pub fn reset(state: *State) void {
    state.* = .{};
}
