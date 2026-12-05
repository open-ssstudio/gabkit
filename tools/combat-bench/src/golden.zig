//! Committed outcomes of the two replays. `zig build check` fails when any of them moves; a legitimate change (a rules
//! or art change, a different draw-list shape) edits this file in the same commit and says why. The warm-up allocation
//! ceilings are the exception: they live in `warm_ceilings.zon`.
const ceilings = @import("warm_ceilings.zon");

pub const Relay = struct {
    frames: usize,
    hp: u16,
    wave: u8,
    /// Hash of the battle state after every tick.
    state_hash: u64,
    /// Hash of what the host batched for every frame: its quad and draw counts and `Drawer.frameDigest` (every vertex,
    /// positions to 1/64 px, and each run's texture order, clip and counts).
    draw_hash: u64,
    /// Committed ceilings for the peak over the replay (a little above today's peak).
    max_vertices: usize,
    max_draws: usize,
    /// Ceilings for what the warm-up pass allocates: Zig allocator calls and bytes, and FreeType/HarfBuzz calls (from
    /// `warm_ceilings.zon`). The gate pass allocates nothing, so a leak or growth that never settles shows here.
    max_warm_calls: usize,
    max_warm_bytes: usize,
    max_warm_native: usize,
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
    /// Ceilings for what the warm-up pass allocates: Zig allocator calls and bytes, and FreeType/HarfBuzz calls (from
    /// `warm_ceilings.zon`). The gate pass allocates nothing, so a leak or growth that never settles shows here.
    max_warm_calls: usize,
    max_warm_bytes: usize,
    max_warm_native: usize,
};

pub const relay: Relay = .{
    .frames = 780,
    .hp = 38,
    .wave = 2,
    .state_hash = 0x8880af8ab4317e3b,
    .draw_hash = 0x6d033b763af6247e,
    .max_vertices = 2700,
    .max_draws = 64,
    .max_warm_calls = ceilings.relay.calls,
    .max_warm_bytes = ceilings.relay.bytes,
    .max_warm_native = ceilings.relay.native,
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
    .draw_hash = 0x479ceb2b01971e20,
    .max_vertices = 8700,
    .max_draws = 100,
    .max_warm_calls = ceilings.siege.calls,
    .max_warm_bytes = ceilings.siege.bytes,
    .max_warm_native = ceilings.siege.native,
};

/// The same siege replay drawn with sprite materials (`Rig.useMaterials`: chill and flash on the default path, an additive
/// charge tint and an outline as materials): the simulation is identical to `siege`, so
/// only the draw hash and the draw ceilings differ. Added with R2; `siege` and `relay` above are unchanged.
pub const siege_materials = struct {
    pub const state_hash = siege.state_hash;
    pub const draw_hash: u64 = 0xf498b3162d31464d;
    pub const max_vertices = siege.max_vertices;
    pub const max_draws: usize = 100;
};

/// The same siege replay drawn through the post chain at the medium tier (`Rig.usePost`: the field in the world target with
/// bloom, grade, vignette and a flash, the HUD after it): the simulation is identical to `siege`, so only the draw hash
/// and the ceilings differ. Added with R3; `relay`, `siege` and `siege_materials` above are unchanged.
pub const siege_post = struct {
    pub const state_hash = siege.state_hash;
    pub const draw_hash: u64 = 0x776f7db9f46c2466;
    pub const max_vertices: usize = 8700;
    pub const max_draws: usize = 110;
};

/// The same siege replay at night (`Rig.useLights`: the field lit at the medium tier, straight to the output with no post
/// effect, a lantern on the core, a glow on each shot and on struck enemies, the HUD after it). Added with R4; the four
/// goldens above are unchanged. The draw hash covers the lights and the ambient; it changed when the light pass moved ahead of the world pass's runs (the review fix that lets layers after `.lights` draw unlit), and again when a lit frame with post off stopped building a world pass and a composite (it draws straight to the output; the passes are part of the hash).
pub const siege_lit = struct {
    pub const state_hash = siege.state_hash;
    pub const draw_hash: u64 = 0x54cba4cfa3d8511f;
    pub const max_vertices: usize = 8700;
    pub const max_draws: usize = 110;
};
