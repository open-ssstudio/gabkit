//! gk_env3d: the optional environment-effects module of the 3D renderer (docs/3d.md "Environment module hooks"): the interaction field (G3-5a)
//! and the ground fog (G3-4d), and rain (G3-5b), and flat water (G3-4g). It depends on the host's gpu module (`gk_host`) and is
//! reached only through the renderer's public hooks (`gpu.hooks3d`); the renderer never imports it, so a game that does not import `gk_env3d`
//! compiles none of this code or its shaders. A game adds it in its build: `exe.root_module.addImport("gk_env3d", host_dep.module("gk_env3d"))`.
const field3d = @import("src/env3d/field3d.zig");
const ground_fog = @import("src/env3d/ground_fog.zig");
const rain = @import("src/env3d/rain.zig");
const water = @import("src/env3d/water.zig");
const billboard_crowd = @import("src/env3d/billboard_crowd.zig");

pub const shaders = @import("src/env3d/shaders.zig");

/// The interaction field: a window of the ground that follows a point, a fragment sim and the stamps a game pushes into it.
/// Create it with `Field3d.init(allocator, &drawer, config)`. `Field3d.layer()` steps it inside a frame; `Field3d.modulation()` plugs it into `Fog3d`.
pub const Field3d = field3d.Field;
pub const FieldCore3d = field3d.Core;
pub const FieldConfig3d = field3d.Config;
pub const FieldParams3d = field3d.Params;
pub const FieldCapsule3d = field3d.Capsule;
pub const FieldDisc3d = field3d.Disc;
pub const FieldBurst3d = field3d.Burst;
pub const FieldStats3d = field3d.Stats;
/// The stamps one field step takes (`Field3d.capsule`, `disc`, `burst`); the ones past it are counted in `FieldStats3d.dropped`.
pub const field_max_stamps = field3d.max_stamps;
/// The crowd splat's limits (`FieldConfig3d.crowd_capacity`, `Field3d.crowd`): points a field takes (at most) and batches a step takes.
pub const field_max_crowd_capacity = field3d.max_crowd_capacity;
pub const field_max_crowd_batches = field3d.max_crowd_batches;

/// Ground fog: `GroundFogEffect` is the effect object (one per game); `GroundFog3d` the settings of a scene.
pub const GroundFogEffect = ground_fog.GroundFogEffect;
pub const GroundFogStats = ground_fog.Stats;
pub const GroundFog3d = ground_fog.GroundFog3d;
pub const GroundFogCarver3d = ground_fog.GroundFogCarver;
pub const GroundFogField3d = ground_fog.GroundFogField;
pub const GroundFogHint3d = ground_fog.GroundFogHint;
pub const ground_fog_max_lights = ground_fog.fog_max_lights;
pub const ground_fog_max_carvers = ground_fog.ground_fog_max_carvers;
/// The ground fog's CPU half, which the tests pin: its seamless noise texture (`ground_fog_noise_size` squared bytes for a seed) and the
/// grid's index buffer for a resolution.
pub const ground_fog_noise = ground_fog.groundFogNoise;
pub const ground_fog_indices = ground_fog.groundFogIndices;
pub const ground_fog_noise_size = ground_fog.gfog_noise_size;
/// Quads a side of one fog tile (the grid is drawn as the tiles in view; `GroundFogEffect.stats` counts them).
pub const ground_fog_tile_quads = ground_fog.fog_tile_quads;

/// Rain: `RainEffect` is the effect object (one per game); `Rain3d` the settings of a scene (`Scene3d.effects`, with `Scene3d.wet` for the wet
/// surfaces and `Instance3d.occluder` for the roofs). `Rain3d.wetFor` gives the scene's `Wet3d` the rain's intensity, clock and floor.
pub const RainEffect = rain.RainEffect;
pub const RainStats = rain.Stats;
pub const RainHint3d = rain.Hint;
pub const Rain3d = rain.Rain3d;
pub const RainDrops3d = rain.Drops;
pub const RainVolume3d = rain.Volume;
pub const RainOcclusion3d = rain.Occlusion;
/// Lightning: `Flash3d{ start, duration, seed }`, `flashLevel3d` (the 0 to 1 envelope) and `flashLighting3d` (the `Lighting3d` with a flash added).
pub const Flash3d = rain.Flash;
pub const FlashLook3d = rain.FlashLook;
pub const flashLevel3d = rain.flashLevel;
pub const flashLighting3d = rain.flashLighting;
/// The rain's CPU half, which the tests pin: where a drop is and how many there are.
pub const rain_streak_count = rain.streakCount;
pub const rain_splash_count = rain.splashCount;

pub const Water3d = water.Water3d;
pub const WaterEffect = water.WaterEffect;
pub const WaterHint = water.WaterHint;
pub const WaterStats = water.Stats;
pub const water_map_side = water.map_side;

test {
    _ = field3d;
    _ = ground_fog;
    _ = rain;
    _ = @import("tests/env3d/ground_fog3d.zig");
    _ = @import("tests/env3d/format_prewarm.zig");
    _ = @import("tests/env3d/rain3d.zig");
    _ = @import("tests/env3d/field3d.zig");
    _ = @import("tests/env3d/water3d.zig");
}

/// Pre-rendered billboard crowds (GKIT-107, docs/3d.md "Billboard crowds"): `BillboardCrowdEffect.init(&drawer, atlas)` uploads a baked atlas and
/// `effect(&settings)` goes in `Scene3d.effects`; `tools/billboard-bake.zig` bakes the atlas.
pub const BillboardCrowdEffect = billboard_crowd.BillboardCrowdEffect;
pub const BillboardCrowd3d = billboard_crowd.BillboardCrowd3d;
pub const BillboardSprite = billboard_crowd.Sprite;
pub const BillboardAtlas = billboard_crowd.Atlas;
pub const BillboardCrowdStats = billboard_crowd.Stats;
pub const billboard_max_clips = billboard_crowd.max_clips;
