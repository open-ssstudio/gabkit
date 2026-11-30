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

/// Applies an effect. An active slot keeps the longer duration and the stronger power.
pub fn apply(s: *Status, kind: Kind, ticks: u16, power: f32) void {
    const sl = slot(s, kind);
    const active = sl.ticks > 0;
    sl.ticks = @max(sl.ticks, ticks);
    sl.power = if (active) @max(sl.power, power) else power;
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
