//! The built-in low-pass bus insert: a 12 or 24 dB per octave filter whose cutoff the game sets in Hz and which glides to
//! each new cutoff, so a sweep has no zipper noise. Use it to muffle the game under a pause menu or underwater.
//!
//!     var muffle = audio.defaults.lowpass.Instance.init(.{});            // 20 kHz: wide open
//!     const id = try mixer.addInsert(sfx_bus, muffle.insert(), .{});
//!     muffle.set(.cutoff_hz, 700);                                       // glides there over about `smooth_ms`
//!
//! It is a trapezoidal state-variable filter (Zavalishin), which stays stable while its cutoff moves. The cutoff glides
//! exponentially in log-frequency (a one-pole with time constant `smooth_ms`) and the coefficients are refreshed every 16
//! frames. It imports only the public insert API.
const std = @import("std");
const insert = @import("../insert.zig");

pub const Frame = insert.Frame;

pub const Settings = struct {
    /// Cutoff in Hz (-3 dB point for `q` = 0.7071); clamped to 20 Hz .. 0.45 times the sample rate.
    cutoff_hz: f32 = 20_000,
    /// Resonance of the filter; 0.7071 is flat (Butterworth) and puts the -3 dB point at the cutoff. Clamped to 0.3 .. 12.
    /// With two stages each uses the square root, so the peak at the cutoff is `q` for the pair, not `q` squared.
    q: f32 = 0.7071,
    /// 1 for 12 dB per octave, 2 for 24 dB per octave. Changing it is a step, not a glide (the second stage starts from
    /// silence, and it is held cleared while `stages` is 1); set it while the bus is quiet or accept a small click.
    stages: u32 = 1,
    /// Time constant of the cutoff glide in ms; 0 jumps at once (a step in the filter, not in the signal).
    smooth_ms: f32 = 30,
};

pub const State = struct {
    primed: bool = false,
    /// The gliding cutoff, as the natural log of Hz.
    ln_cutoff: f32 = 0,
    coef_ln: f32 = -1,
    coef_q: f32 = -1,
    a1: f32 = 0,
    a2: f32 = 0,
    a3: f32 = 0,
    /// Integrator states by stage and channel.
    ic1: [2][2]f32 = @splat(@splat(0)),
    ic2: [2][2]f32 = @splat(@splat(0)),
};

/// An instance to add to a bus: `Instance.init(settings)`, `.set(.cutoff_hz, hz)`, `.insert()`.
pub const Instance = insert.Bound(@This());

const block = 16;

fn clampFinite(value: f32, low: f32, high: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, low, high) else fallback;
}

pub fn process(state: *State, settings: Settings, frames: []Frame, info: *const insert.Info) void {
    const rate = info.sample_rate;
    const cutoff = clampFinite(settings.cutoff_hz, 20, 0.45 * rate, 20_000);
    const q = clampFinite(settings.q, 0.3, 12, 0.7071);
    const stages: usize = std.math.clamp(settings.stages, 1, 2);
    const q_stage = if (stages == 2) @sqrt(q) else q;
    const smooth = clampFinite(settings.smooth_ms, 0, 60_000, 30);
    const target = @log(cutoff);
    if (!state.primed) {
        state.primed = true;
        state.ln_cutoff = target;
    }
    // Per block: the fraction of the remaining distance (in log Hz) covered.
    const alpha: f32 = if (smooth == 0) 1 else 1 - @exp(-@as(f32, block) * 1000 / (rate * smooth));

    var start: usize = 0;
    while (start < frames.len) : (start += block) {
        const part = frames[start..@min(start + block, frames.len)];
        const gap = target - state.ln_cutoff;
        state.ln_cutoff = if (@abs(gap) < 1e-5) target else state.ln_cutoff + gap * alpha;
        if (state.ln_cutoff != state.coef_ln or q_stage != state.coef_q) {
            const g = @tan(std.math.pi * @exp(state.ln_cutoff) / rate);
            const k = 1 / q_stage;
            state.a1 = 1 / (1 + g * (g + k));
            state.a2 = g * state.a1;
            state.a3 = g * state.a2;
            state.coef_ln = state.ln_cutoff;
            state.coef_q = q_stage;
        }
        const a1 = state.a1;
        const a2 = state.a2;
        const a3 = state.a3;
        for (part) |*frame| {
            inline for (0..2) |ch| {
                var x = frame[ch];
                for (0..stages) |s| {
                    const v3 = x - state.ic2[s][ch];
                    const v1 = a1 * state.ic1[s][ch] + a2 * v3;
                    const v2 = state.ic2[s][ch] + a2 * state.ic1[s][ch] + a3 * v3;
                    state.ic1[s][ch] = 2 * v1 - state.ic1[s][ch];
                    state.ic2[s][ch] = 2 * v2 - state.ic2[s][ch];
                    x = v2;
                }
                frame[ch] = x;
            }
        }
        // The second stage holds no state while it is off, so switching it on starts from silence.
        if (stages == 1) {
            state.ic1[1] = .{ 0, 0 };
            state.ic2[1] = .{ 0, 0 };
        }
        // A NaN in the input must not stay in the filter, and a decayed state must not go denormal.
        inline for (0..2) |s| inline for (0..2) |ch| {
            const sum = state.ic1[s][ch] + state.ic2[s][ch];
            if (!std.math.isFinite(sum)) {
                state.ic1[s][ch] = 0;
                state.ic2[s][ch] = 0;
            } else if (@abs(state.ic1[s][ch]) < 1e-20 and @abs(state.ic2[s][ch]) < 1e-20) {
                state.ic1[s][ch] = 0;
                state.ic2[s][ch] = 0;
            }
        };
    }
}

/// Clears the filter memory; the cutoff snaps to the current setting on the next chunk.
pub fn reset(state: *State) void {
    state.* = .{};
}
