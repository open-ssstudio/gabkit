//! Committed outcomes of the two replays. `zig build check` fails when any of them moves; a legitimate change (a rules
//! or art change, a different draw-list shape) edits this file in the same commit and says why.
pub const Relay = struct {
    frames: usize,
    hp: u16,
    wave: u8,
    /// Hash of the battle state after every tick.
    state_hash: u64,
    /// Hash of the quad and draw counts the host batched for every frame: the draw-list shape.
    draw_hash: u64,
    /// Committed ceilings for the peak over the replay (a little above today's peak).
    max_vertices: usize,
    max_draws: usize,
};

pub const Siege = struct {
    frames: usize,
    launched: u32,
    kills: u32,
    chains: u32,
    shatters: u32,
    reflects: u32,
    dropped: u32,
    shard_hits: u32,
    core_hits: u32,
    hp: u16,
    peak_enemies: usize,
    peak_shots: usize,
    peak_effects: usize,
    crossfire_tick: u32,
    reaction_tick: u32,
    state_hash: u64,
    draw_hash: u64,
    max_vertices: usize,
    max_draws: usize,
};

pub const relay: Relay = .{
    .frames = 780,
    .hp = 38,
    .wave = 2,
    .state_hash = 0x8880af8ab4317e3b,
    .draw_hash = 0x50bea5e8814fb705,
    .max_vertices = 2700,
    .max_draws = 64,
};

pub const siege: Siege = .{
    .frames = 1200,
    .launched = 7141,
    .kills = 1490,
    .chains = 460,
    .shatters = 21,
    .reflects = 5822,
    .dropped = 0,
    .shard_hits = 42,
    .core_hits = 286,
    .hp = 545,
    .peak_enemies = 480,
    .peak_shots = 727,
    .peak_effects = 89,
    .crossfire_tick = 1149,
    .reaction_tick = 406,
    .state_hash = 0xaec48163c60a5726,
    .draw_hash = 0x74e3e0bbaf600574,
    .max_vertices = 8700,
    .max_draws = 100,
};
