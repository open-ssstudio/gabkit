//! Status: fixed effect slots, counted in simulation ticks so `step` needs no dt.

pub const Kind = enum { burn, slow, stun };

pub const Slot = struct {
    /// Ticks left; 0 means inactive.
    ticks: u16 = 0,
    /// Burn: damage per tick. Slow: fraction of speed removed, 0..1. Stun: unused.
    power: f32 = 0,
};

pub const Status = struct {
    burn: Slot = .{},
    slow: Slot = .{},
    stun: Slot = .{},
};

pub fn slot(s: *Status, kind: Kind) *Slot {
    return switch (kind) {
        .burn => &s.burn,
        .slow => &s.slow,
        .stun => &s.stun,
    };
}

/// Applies an effect to its slot as a whole: a stronger power replaces both ticks and power, an equal power keeps
/// the longer ticks, a weaker one is ignored. Slow power is clamped to 0..1. Stun has no power: only ticks compare.
pub fn apply(s: *Status, kind: Kind, ticks: u16, power: f32) void {
    const sl = slot(s, kind);
    if (ticks == 0 or power != power) return;
    const p: f32 = switch (kind) {
        .slow => @min(@max(power, 0), 1),
        .stun => 0,
        .burn => power,
    };
    if (sl.ticks == 0 or p > sl.power) {
        sl.ticks = ticks;
        sl.power = p;
    } else if (p == sl.power) {
        sl.ticks = @max(sl.ticks, ticks);
    }
}

pub fn has(s: Status, kind: Kind) bool {
    return switch (kind) {
        .burn => s.burn.ticks > 0,
        .slow => s.slow.ticks > 0,
        .stun => s.stun.ticks > 0,
    };
}

pub fn clear(s: *Status) void {
    s.* = .{};
}

/// Runs one tick: counts every active slot down and returns this tick's damage over time.
pub fn step(s: *Status) f32 {
    var dot: f32 = 0;
    if (s.burn.ticks > 0) {
        dot += s.burn.power;
        s.burn.ticks -= 1;
    }
    if (s.slow.ticks > 0) s.slow.ticks -= 1;
    if (s.stun.ticks > 0) s.stun.ticks -= 1;
    if (s.burn.ticks == 0) s.burn.power = 0;
    if (s.slow.ticks == 0) s.slow.power = 0;
    return dot;
}

/// Movement multiplier: 0 while stunned, else `1 - slow`.
pub fn speedScale(s: Status) f32 {
    if (s.stun.ticks > 0) return 0;
    if (s.slow.ticks > 0) return @max(0, 1 - s.slow.power);
    return 1;
}
