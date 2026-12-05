//! Ground fog (docs/3d.md "Ground fog (G3-4d)") as an environment effect: the settings and their sanitising, the noise texture, the grid and its
//! index buffers, the pipelines and the pass. The renderer knows none of it: a scene lists `GroundFogEffect.effect(&settings)` in
//! `Scene3d.effects` (docs/3d.md "Environment module hooks"), and the effect draws after the scene's main pass, sampling the depth it stored.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const gk_rng = @import("gk_rng");
const shaders = @import("shaders.zig");
const detail_atlas = @import("fog_detail.zig");
const sdl = host.sdl;
const gpu = host.gpu;
const hooks = gpu.hooks3d;

pub const Texture = hooks.Texture;

fn finiteOrDefault(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) v else fallback;
}

/// A top-down disturbance texture for the ground fog (G3-5's interaction field): `rect` is the world rectangle it covers
/// (min x, min z, max x, max z; u from x, v from z). R is the carved amount (0 rest, 1 cleared, below 0 piled up); GB, the velocity
/// in uv per second, advects the fog's noise when `GroundFog3d.flow` is above 0. Outside the rectangle the fog is undisturbed. A 2D texture (not an array) that is
/// sampled linearly and clamped; the static carvers of `GroundFog3d` stand in while there is none.
pub const GroundFogField = struct {
    texture: Texture,
    rect: [4]f32,
};

/// How many carvers a ground fog takes (`GroundFog3d.carvers`).
pub const ground_fog_max_carvers = 8;

/// A circle that clears the ground fog (`GroundFog3d.carvers`): the carved amount is `strength` at the centre and eases to nothing
/// from 40% of `radius` out to the rim. It feeds the same slot as the disturbance texture a later simulation writes (the fog's
/// thickness is scaled by `1 - carved`), so a carver is a hole down to the floor.
pub const GroundFogCarver = struct {
    x: f32 = 0,
    z: f32 = 0,
    /// Metres from the centre to the rim (0.001 to 1000).
    radius: f32 = 1,
    /// 0 (nothing) to 1 (cleared to the floor at the centre).
    strength: f32 = 1,
};

/// Ground fog of a scene (docs/3d.md "Ground fog (G3-4d)"), ported from OrdinaryCicada's "Cheap Interactive Ground Fog" (CC0): one
/// displaced grid mesh around the player, drawn after the scene's opaque geometry in a pass of its own. The height of each vertex is
/// the fog's thickness, made of two scrolling samples of a seamless noise texture (the hills), a slow coverage noise and the disc's
/// soft edge; each vertex also computes it with four taps for a smooth normal and layer depth, which the rasteriser interpolates. The opacity is a fake volume, the length of
/// the view ray between the fog's surface and the scene's depth behind it. The fog is lit by the sun (with its cascaded shadow) and
/// the ambient. It needs the scene's depth kept for sampling (the scene's pass stores it); a scene without it renders byte for byte as
/// before. The field names and defaults are the Godot project's; inputs are sanitised like the other fogs' (non-finite values fall
/// back to the defaults and the limits below apply).
pub const GroundFog3d = struct {
    /// Radius (m) of the fog disc around `center` (2 to 64) and the width of its soft edge (0 to `radius`).
    radius: f32 = 24,
    edge_softness: f32 = 16,
    /// Quads per side of the grid mesh (32 to 512): the mesh covers `2 * radius`. The shape is evaluated per vertex and interpolated, so detail below one cell (`2 * radius / resolution`) is lost.
    resolution: u16 = 256,
    /// World Y of the fog layer's base.
    base_y: f32 = 0,
    /// The fog's greatest height above the ground (0 to 100 m; the hills vary it from 0.4 to 1.2 times) and the extinction per
    /// metre of view ray (0 to 100). Either at 0 is no fog.
    fog_height: f32 = 0.46,
    density: f32 = 7.6,
    /// Linear colour, 0 to 64 a channel, in the scene's render space (the default is the project's (0.82, 0.81, 0.76) sRGB).
    color: [3]f32 = .{ 0.6445, 0.6231, 0.5395 },
    /// 0 is the flat colour, 1 is lit and shadowed by the scene's sun and ambient (the rest stays the flat colour).
    lighting: f32 = 0.8,
    /// Fog thinner than this (m) fades out, so it melts into the ground instead of ending in a hard edge (0.01 to 10). The Godot shader's
    /// own default and what the recorded reference shows; the project script's export is 1.0, which gives a far thinner fog.
    ground_softness: f32 = 0.3,
    /// The hills: 1 / metres of noise (0.001 to 0.5), the wind's drift in noise-uv per second and how fast the second layer, which
    /// goes the other way, changes shape (0 to 1).
    hill_scale: f32 = 0.03,
    wind: [2]f32 = .{ 0.03, 0.012 },
    morph_speed: f32 = 0.05,
    /// Big slow patches that thin the fog out: the noise's scale (1 / m) and drift, and the smoothstep cutoff and softness it passes
    /// through (the defaults are the Godot shader's; the cutoff 0 and softness 1 of the project make it barely active).
    coverage_scale: f32 = 0.015,
    coverage_drift: [2]f32 = .{ 0.006, 0.004 },
    coverage_cutoff: f32 = 0,
    coverage_softness: f32 = 1,
    /// The fog fades out within this many metres of the camera (0 to 100).
    camera_fade: f32 = 1.5,
    /// The disc's centre (the player), world x and z. The mesh follows it snapped to a texel of the grid, and the noise is a function of
    /// the world position, so it does not swim as the player moves.
    center: [2]f32 = .{ 0, 0 },
    /// The sun's cascaded shadow darkens the fog (needs `Scene3d.shadows`; without it, or without a sun, it does nothing).
    shadows: bool = true,
    /// Moves the noise to another place (the same fog, elsewhere): a fixed value is a fixed picture at a fixed `time`.
    seed: u32 = 0,
    /// Seconds, the game's clock: the noise is a pure function of position and this (the renderer reads no clock).
    time: f32 = 0,
    /// Circles that clear the fog (the player, a lantern); only the first `carver_count` count.
    carvers: [ground_fog_max_carvers]GroundFogCarver = @splat(.{}),
    carver_count: u8 = 0,
    /// The disturbance a simulation feeds instead of the carvers (which are then ignored): null uses the carvers.
    field: ?GroundFogField = null,
    /// G3-4e, off by default. Lights in the fog: the scene's lights near
    /// the disc (`GroundFogEffect` picks the top `fog_max_lights` by strength) light the fog's surface like the sun does (`light_diffuse`, a
    /// gain 0 to 64 on the wrapped Lambert, times `lighting`) and scatter inside it (`light_glow`, a gain 0 to 64): the glow is read at
    /// `glow_height` (0 to 1) of the layer's depth above the ground, with the light's falloff softened by `glow_core` (m^2, 0.01 to 100) so a
    /// lantern does not hot-spot.
    light_diffuse: f32 = 0,
    light_glow: f32 = 0,
    glow_height: f32 = 0.6,
    glow_core: f32 = 0.5,
    /// Peak linear channel of in-scatter after soft limiting. Zero leaves the glow unchanged.
    glow_max: f32 = 0,
    /// Keeps the first submitted light in slot zero when it reaches the slab. Other lights compete by score.
    prioritize_first_light: bool = false,
    /// March the sun shadow and in-scatter of up to this many atlas-granted local lights (0: legacy lighting, 1 to 4).
    /// Local in-scatter uses `light_glow`. The sun march takes the cascades when `shadows` is on.
    light_shadows: u8 = 0,
    /// Atlas samples per march step (1 to 4). Halton offsets follow the nearest 30 Hz tick of `time`. The march adds a per-pixel phase.
    shadow_taps: u8 = 1,
    /// Flow advection from the field's velocity (GB; only with a `field`): a gain 0 to 16 on the flow (0 is off) that carries both noise
    /// layers along it in two cross-faded phases of `flow_period` seconds (0.2 to 30), the displacement compressed smoothly towards
    /// `flow_max` metres (0.01 to 20). The clock is `time`.
    flow: f32 = 0,
    flow_period: f32 = 1.6,
    flow_max: f32 = 1.2,
    /// Stationary curl-noise deformation of both hills, coverage and detail (metres, 0 to 3).
    /// Wind translates them together, with separate ribbon drift disabled and atlas slice tilt set to zero.
    /// The broad detail lobe follows the primary hill. morph_speed drives atlas churn, while flow_period sets the hill phases.
    idle_morph: f32 = 0,
    /// When flow is enabled, carry billows, erosion and wisps with the field's two-phase flow map.
    detail_flow: bool = false,
    /// For a positive carve, multiply density by the remaining height fraction raised to this power (0 to 8).
    /// Zero uses the height change alone.
    carve_density_power: f32 = 0,
    /// Relative height and density variation of the billows (0 to 1). Their churn follows `morph_speed`.
    billow_strength: f32 = 0,
    /// Directional lighting of the billows and occlusion in their creases (0 to 1).
    self_shading: f32 = 0,
    /// Wind-aligned erosion of thin bank edges (0 to 1).
    edge_erosion: f32 = 0,
    /// Thin streamers between banks at low density (0 to 1). The existing `wind` sets their axis and drift.
    wisps: f32 = 0,
    /// Extra in-scatter at local lights and around partial carves (0 to 1). Respects `glow_max`.
    light_bowls: f32 = 0,
    /// Fade over this depth difference along the view ray at surfaces above the contact floor (metres, 0 to 10).
    contact_fade: f32 = 0,
    /// World Y of the floor used by contact fade (-1e6 to 1e6). Null follows `base_y`.
    contact_floor_y: ?f32 = null,
    /// Weight of blue-noise alpha quantization before post-processing (0 to 1).
    alpha_dither: f32 = 0,
    /// Low-resolution world pixel at the viewport's top-left, before the post upscale's subpixel slide.
    /// Null derives the origin from the orthographic view; a perspective viewport defaults to its own origin.
    world_pixel_origin: ?[2]i32 = null,

    /// A low, nearly opaque blue-white bank with shaded lobes and broken edges.
    pub fn denseBank() GroundFog3d {
        return .{
            .fog_height = 0.72,
            .density = 52,
            .color = .{ 0.73, 1.04, 1.55 },
            .lighting = 0.77,
            .ground_softness = 0.075,
            .hill_scale = 0.07,
            .coverage_softness = 0.64,
            .wind = .{ 0, 0 },
            .coverage_drift = .{ 0, 0 },
            .morph_speed = 0.31,
            .idle_morph = 0.46,
            .flow = 2.2,
            .flow_period = 1.9,
            .flow_max = 1.4,
            .detail_flow = true,
            .carve_density_power = 5.5,
            .billow_strength = 0.7,
            .self_shading = 0.85,
            .edge_erosion = 0.7,
            .wisps = 0.45,
        };
    }

    /// This fog with every field inside its limits (non-finite values take the defaults).
    pub fn sanitized(in: GroundFog3d) GroundFog3d {
        const d: GroundFog3d = .{};
        var f = in;
        f.radius = std.math.clamp(finiteOrDefault(f.radius, d.radius), 2, 64);
        f.edge_softness = std.math.clamp(finiteOrDefault(f.edge_softness, d.edge_softness), 1e-3, f.radius);
        f.resolution = std.math.clamp(f.resolution, 32, 512);
        f.base_y = std.math.clamp(finiteOrDefault(f.base_y, d.base_y), -1e6, 1e6);
        f.fog_height = std.math.clamp(finiteOrDefault(f.fog_height, d.fog_height), 0, 100);
        f.density = std.math.clamp(finiteOrDefault(f.density, d.density), 0, 100);
        for (&f.color, d.color) |*c, fallback| c.* = std.math.clamp(finiteOrDefault(c.*, fallback), 0, 64);
        f.lighting = std.math.clamp(finiteOrDefault(f.lighting, d.lighting), 0, 1);
        f.ground_softness = std.math.clamp(finiteOrDefault(f.ground_softness, d.ground_softness), 0.01, 10);
        f.hill_scale = std.math.clamp(finiteOrDefault(f.hill_scale, d.hill_scale), 0.001, 0.5);
        for (&f.wind, d.wind) |*c, fallback| c.* = std.math.clamp(finiteOrDefault(c.*, fallback), -10, 10);
        f.morph_speed = std.math.clamp(finiteOrDefault(f.morph_speed, d.morph_speed), 0, 1);
        f.coverage_scale = std.math.clamp(finiteOrDefault(f.coverage_scale, d.coverage_scale), 0.0005, 0.5);
        for (&f.coverage_drift, d.coverage_drift) |*c, fallback| c.* = std.math.clamp(finiteOrDefault(c.*, fallback), -10, 10);
        f.coverage_cutoff = std.math.clamp(finiteOrDefault(f.coverage_cutoff, d.coverage_cutoff), 0, 1);
        f.coverage_softness = std.math.clamp(finiteOrDefault(f.coverage_softness, d.coverage_softness), 0.01, 1);
        f.camera_fade = std.math.clamp(finiteOrDefault(f.camera_fade, d.camera_fade), 1e-3, 100);
        for (&f.center, d.center) |*c, fallback| c.* = std.math.clamp(finiteOrDefault(c.*, fallback), -1e6, 1e6);
        f.time = std.math.clamp(finiteOrDefault(f.time, d.time), -1e6, 1e6);
        f.carver_count = @min(f.carver_count, ground_fog_max_carvers);
        f.light_diffuse = std.math.clamp(finiteOrDefault(f.light_diffuse, d.light_diffuse), 0, 64);
        f.light_glow = std.math.clamp(finiteOrDefault(f.light_glow, d.light_glow), 0, 64);
        f.glow_height = std.math.clamp(finiteOrDefault(f.glow_height, d.glow_height), 0, 1);
        f.glow_core = std.math.clamp(finiteOrDefault(f.glow_core, d.glow_core), 0.01, 100);
        f.glow_max = std.math.clamp(finiteOrDefault(f.glow_max, d.glow_max), 0, 64);
        f.light_shadows = @min(f.light_shadows, max_shaft_lights);
        f.shadow_taps = std.math.clamp(f.shadow_taps, 1, 4);
        f.flow = std.math.clamp(finiteOrDefault(f.flow, d.flow), 0, 16);
        f.flow_period = std.math.clamp(finiteOrDefault(f.flow_period, d.flow_period), 0.2, 30);
        f.flow_max = std.math.clamp(finiteOrDefault(f.flow_max, d.flow_max), 0.01, 20);
        f.idle_morph = std.math.clamp(finiteOrDefault(f.idle_morph, d.idle_morph), 0, 3);
        f.carve_density_power = std.math.clamp(finiteOrDefault(f.carve_density_power, d.carve_density_power), 0, 8);
        inline for (.{ "billow_strength", "self_shading", "edge_erosion", "wisps", "light_bowls", "alpha_dither" }) |name| {
            @field(f, name) = std.math.clamp(finiteOrDefault(@field(f, name), 0), 0, 1);
        }
        f.contact_fade = std.math.clamp(finiteOrDefault(f.contact_fade, 0), 0, 10);
        if (f.contact_floor_y) |y| f.contact_floor_y = std.math.clamp(finiteOrDefault(y, f.base_y), -1e6, 1e6);
        for (&f.carvers) |*c| {
            c.x = std.math.clamp(finiteOrDefault(c.x, 0), -1e6, 1e6);
            c.z = std.math.clamp(finiteOrDefault(c.z, 0), -1e6, 1e6);
            c.radius = std.math.clamp(finiteOrDefault(c.radius, 1), 0.001, 1000);
            c.strength = std.math.clamp(finiteOrDefault(c.strength, 1), 0, 1);
        }
        return f;
    }

    /// Whether the fog draws anything at all (a sanitised fog with density and height).
    pub fn active(in: GroundFog3d) bool {
        const f = in.sanitized();
        return f.density > 0 and f.fog_height > 0;
    }

    /// The fog a graphics preset allows (docs/host.md "Graphics presets"). It is null when the preset has no ground fog, so the game
    /// leaves the effect out of `Scene3d.effects`. Otherwise it is the same settings with `resolution` and `light_shadows` no higher than
    /// the preset's. Everything else, the look included, stays the game's. The result is a copy: keep it alive until `Drawer.render`
    /// has returned, because the effect points at it.
    pub fn limited(in: GroundFog3d, preset: gpu.GraphicsPreset) ?GroundFog3d {
        const limit = preset.ground_fog_limit orelse return null;
        var out = in;
        out.resolution = @min(out.resolution, limit.resolution);
        out.light_shadows = @min(out.light_shadows, limit.light_shadows);
        return out;
    }
};

/// Quads per side of a fog tile: the grid is drawn as the tiles that touch the camera's view, all from one index buffer of this size.
/// `ground-fog.vert` reads it from `Uniform.fwd.w`, and the tile list it indexes is `fog_max_tiles` long.
pub const fog_tile_quads: u32 = 16;
const grid_max_quads = 512;
const tiles_axis_max = (grid_max_quads + fog_tile_quads - 1) / fog_tile_quads;
/// The tile list's capacity: every tile of the largest grid (`GroundFog3d.resolution` 512).
pub const fog_max_tiles = tiles_axis_max * tiles_axis_max;
// `ground-fog.vert` declares `uvec4 tile_list[256]` (four tiles to a uvec4), and SDL's Vulkan backend limits a pushed uniform block
// (`MAX_UBO_SECTION_SIZE`) to 4096 bytes; `draw` always pushes the whole list.
comptime {
    std.debug.assert(fog_max_tiles == 4 * 256);
    std.debug.assert(fog_max_tiles * @sizeOf(u32) <= 4096);
}

/// The errors of `GroundFogEffect.prepare`. `GridCacheFull` is never returned since 0.1.2 (the grid is drawn as tiles from one index buffer, so
/// there is no per-resolution cache to fill); it stays in the set so a game's `switch` on it still compiles.
pub const PrepareError = error{GridCacheFull} || @typeInfo(@typeInfo(@TypeOf(gpu.Drawer.prepareSceneEffect)).@"fn".return_type.?).error_union.error_set;

/// What `GroundFogEffect.prepare` builds ahead of a frame with ground fog: the noise texture, the samplers, the tile index buffer and the pipelines.
pub const GroundFogHint = struct {
    /// Ignored since the grid is drawn as tiles from one index buffer (GKIT-87.1); kept so a call that names it still compiles.
    resolutions: []const u32 = &.{256},
    /// Whether scenes take the sun's shadow (the lit pipeline; call `prepareLights` for the atlas).
    shadows: bool = true,
    /// The world target's size in physical pixels (`Drawer.worldPixels`; 0: unknown): when set, the readable depth texture the fog samples
    /// is built for that size now, so the first fogged frame creates no texture. A size not warmed here is built by the first frame that has it.
    viewport: [2]u32 = .{ 0, 0 },
    /// Whether scenes will use flow or fog lighting (`GroundFog3d.flow`, `light_diffuse`, `light_glow`, `light_bowls`): their pipelines are
    /// built now too (with the sun-shadow one when `shadows`). Without it they are built by the first frame that needs them, at the frame boundary.
    fx: bool = false,
    /// Also prewarm the variants for `idle_morph`, `detail_flow` and `carve_density_power`, including shafts when requested.
    motion: bool = false,
    /// Pre-warm the variant for `GroundFog3d.light_shadows > 0` and its FX fallback (FX-lit also when `shadows` is true).
    shafts: bool = false,
    /// Prepare the texture used for billows, self-shading, erosion, wisps and alpha dither. Those features stay off until it is ready.
    detail: bool = false,
};

/// The uniform (the `Fog` block of ground-fog.glsl, std140), pushed to both stages. `view_proj` (cropped to the scene's
/// viewport), `screen`, the output encoding and the lit fields are filled at encode, when the target and the light buffer are known.
const Uniform = extern struct {
    view_proj: [16]f32 = @splat(0),
    grid: [4]f32 = @splat(0),
    look: [4]f32 = @splat(0),
    drift: [4]f32 = @splat(0),
    cover: [4]f32 = @splat(0),
    disc: [4]f32 = @splat(0),
    tint: [4]f32 = @splat(0),
    shading: [4]f32 = @splat(0),
    eye: [4]f32 = @splat(0),
    fwd: [4]f32 = @splat(0),
    clip_map: [4]f32 = @splat(0),
    screen: [4]f32 = @splat(0),
    sun: [4]f32 = @splat(0),
    sun_color: [4]f32 = @splat(0),
    sky: [4]f32 = @splat(0),
    ground: [4]f32 = @splat(0),
    field: [4]f32 = @splat(0),
    carver: [ground_fog_max_carvers][4]f32 = @splat(@splat(0)),
    lit_info: [4]u32 = @splat(0),
    sun_shadow: [4]f32 = @splat(0),
    splits: [4]f32 = @splat(0),
    shadow_bias: [4]f32 = @splat(0),
    cfog: hooks.ClassicFog = .{},
    detail: [4]f32 = @splat(0),
    detail_phase: [4]f32 = @splat(0),
    ribbon: [4]f32 = @splat(0),
    finish: [4]f32 = @splat(0),
    pixel: [4]f32 = @splat(0),
    /// The baked shape's world rectangle (min x, min z, max x, max z) and its texel (`bake_map`: the texel's size in metres, then 1 / (that size * the target's
    /// size), then the drawn part of the target in texels); `draw` sets them for the MOTION fog.
    bake_rect: [4]f32 = @splat(0),
    bake_map: [4]f32 = @splat(0),
};

/// The most scene lights the fog takes (`GroundFog3d.light_diffuse`, `light_glow`): the top ones by strength. 16 lights of 48 bytes keep the FX
/// uniform at `fx_uniform_bytes` (well inside the 4 KiB the field's sim keeps to, and SDL's 32 KiB uniform buffer); the cost that matters is the
/// per-pixel loop over them.
pub const fog_max_lights = 16;

/// One light as the FX shaders read it (3 vec4s): position and 1 / range; colour times intensity (the renderer's space) and the spot cone's
/// offset; the spot axis and the cone's scale (> 0 for a spot, 0 for a point).
pub const FogLight = extern struct { pos: [4]f32 = @splat(0), col: [4]f32 = @splat(0), axis: [4]f32 = @splat(0) };

/// The block the FX variants append to `Uniform` (`fx_*` of ground-fog.glsl).
const FxBlock = extern struct {
    flow: [4]f32 = @splat(0),
    phase: [4]f32 = @splat(0),
    light: [4]f32 = @splat(0),
    lights: [fog_max_lights]FogLight = @splat(.{}),
};
/// What the FX pipelines are pushed: the base block, then the FX block.
const UniformFx = extern struct { base: Uniform, fx: FxBlock };
const MotionBlock = extern struct {
    idle_flow: [4]f32 = @splat(0),
    detail_wind_and_carve: [4]f32 = @splat(0),
};
const UniformMotion = extern struct { fx: UniformFx, motion: MotionBlock };
const max_shaft_lights = 4;
const ShaftBlock = extern struct {
    slices: [max_shaft_lights]i32 = @splat(-1),
    params: [4]u32 = @splat(0), // local count, taps, masked FX slots, two-bit shaft index per FX slot
    jitter: [4]f32 = @splat(0),
    lights: [max_shaft_lights]FogLight = @splat(.{}),
};
const UniformShafts = extern struct { base: Uniform, fx: FxBlock, shafts: ShaftBlock };
const UniformMotionShafts = extern struct { motion: UniformMotion, shafts: ShaftBlock };
comptime {
    std.debug.assert(@sizeOf(Uniform) % 16 == 0); // std140: the appended vec4s start on a 16-byte boundary
    std.debug.assert(@sizeOf(FxBlock) % 16 == 0);
    std.debug.assert(@sizeOf(ShaftBlock) == 240);
    std.debug.assert(@sizeOf(MotionBlock) == 32);
    std.debug.assert(@sizeOf(UniformMotionShafts) <= 4096);
}
/// The bytes pushed to the plain pipelines and to the FX ones.
pub const uniform_bytes = @sizeOf(Uniform);
pub const fx_uniform_bytes = @sizeOf(UniformFx);

/// The top `fog_max_lights` lights for a fog, in descending strength.
pub const LightPick = struct {
    lights: [fog_max_lights]FogLight = @splat(.{}),
    indices: [fog_max_lights]usize = @splat(0),
    count: u32 = 0,
    /// The lights looked at (all of the list).
    considered: u32 = 0,
};

fn validLight(l: *const hooks.Light) bool {
    for (l.position) |v| if (!std.math.isFinite(v)) return false;
    for (l.color) |v| if (!std.math.isFinite(v)) return false;
    if (!std.math.isFinite(l.range) or l.range <= 0 or !std.math.isFinite(l.intensity) or l.intensity < 0) return false;
    if (l.kind == .spot) for (l.direction) |v| if (!std.math.isFinite(v)) return false;
    return true;
}

/// Picks the lights that reach the fog disc and its slab from `base_y` to `base_y + height`.
/// Lights must pass validation and their range sphere must reach the slab. A spot's ranged cone must also be able to reach it.
/// The best `fog_max_lights` rank by `intensity * max(colour) / (1 + d^2 / range^2)`, where `d` is the distance to the disc's centre.
/// Earlier lights win ties. Deterministic, allocation free.
pub fn selectLights(list: []const hooks.Light, center: [2]f32, radius: f32, base_y: f32, height: f32) LightPick {
    return selectFogLights(list, center, radius, base_y, height, false);
}

fn selectFogLights(list: []const hooks.Light, center: [2]f32, radius: f32, base_y: f32, height: f32, prioritize_first: bool) LightPick {
    var out: LightPick = .{ .considered = @intCast(@min(list.len, std.math.maxInt(u32))) };
    var scores: [fog_max_lights]f32 = undefined;
    for (list, 0..) |*l, index| {
        const candidate = fogCandidate(l, center, radius, base_y, height) orelse continue;
        const score = if (prioritize_first and index == 0) std.math.floatMax(f32) else candidate.score;
        // Insert before the first lower score: an equal score stays behind the earlier light.
        var at: usize = out.count;
        for (scores[0..out.count], 0..) |s, i| if (s < score) {
            at = i;
            break;
        };
        if (at >= fog_max_lights) continue;
        const last = @min(out.count, fog_max_lights - 1);
        var i = last;
        while (i > at) : (i -= 1) {
            scores[i] = scores[i - 1];
            out.lights[i] = out.lights[i - 1];
            out.indices[i] = out.indices[i - 1];
        }
        scores[at] = score;
        out.lights[at] = candidate.light;
        out.indices[at] = index;
        if (out.count < fog_max_lights) out.count += 1;
    }
    return out;
}

fn fogCandidate(l: *const hooks.Light, center: [2]f32, radius: f32, base_y: f32, height: f32) ?struct { light: FogLight, score: f32 } {
    if (!validLight(l)) return null;
    const tint = [3]f32{ l.color[0] * l.intensity, l.color[1] * l.intensity, l.color[2] * l.intensity };
    if (!std.math.isFinite(tint[0] + tint[1] + tint[2])) return null;
    const dx = l.position[0] - center[0];
    const dz = l.position[2] - center[1];
    const dy = l.position[1] - base_y;
    // The sphere reaches the disc's layer: the nearest point of the disc's flat slab (radius, height) to the light.
    const out_h = @max(@sqrt(dx * dx + dz * dz) - radius, 0);
    const out_v = @max(@max(-dy, dy - height), 0);
    if (!(out_h * out_h + out_v * out_v <= l.range * l.range)) return null;
    const packed_light = fogLight(l, tint);
    if (l.kind == .spot and !spotReachesSlab(packed_light, l.range, .{ dx, dy, dz }, radius, height)) return null;
    const d2 = dx * dx + dy * dy + dz * dz;
    const strength = l.intensity * @max(l.color[0], @max(l.color[1], l.color[2]));
    const attenuated = strength / (1 + d2 / (l.range * l.range));
    if (!(attenuated > 0) or !std.math.isFinite(attenuated)) return null;
    return .{ .light = packed_light, .score = attenuated };
}

const ShaftPick = struct {
    block: ShaftBlock = .{},
    indices: [max_shaft_lights]u32 = undefined,
    count: usize = 0,
};

fn fogLightHeight(f: GroundFog3d) f32 {
    // The legacy crest can pile up to 2.4 times the nominal layer.
    return f.fog_height * (2.4 * (1 + 0.55 * f.billow_strength) + 0.36 * f.wisps);
}

fn selectShaftLights(lights: []const hooks.Light, assigned: []const hooks.LocalLightShadow, f: GroundFog3d) ShaftPick {
    var out: ShaftPick = .{};
    var scores: [max_shaft_lights]f32 = undefined;
    const cap = @min(f.light_shadows, max_shaft_lights);
    if (cap == 0) return out;
    const height = fogLightHeight(f);
    for (assigned) |shadow| {
        const index = shadow.light_index;
        const candidate = fogCandidate(&lights[index], f.center, f.radius, f.base_y, height) orelse continue;
        const score = if (f.prioritize_first_light and index == 0) std.math.floatMax(f32) else candidate.score;
        var at = out.count;
        for (scores[0..out.count], 0..) |other, i| if (other < score) {
            at = i;
            break;
        };
        if (at >= cap) continue;
        var i = @min(out.count, cap - 1);
        while (i > at) : (i -= 1) {
            scores[i] = scores[i - 1];
            out.indices[i] = out.indices[i - 1];
            out.block.slices[i] = out.block.slices[i - 1];
            out.block.lights[i] = out.block.lights[i - 1];
        }
        scores[at] = score;
        out.indices[at] = index;
        out.block.slices[at] = @intCast(shadow.first_slice);
        out.block.lights[at] = candidate.light;
        out.count = @min(out.count + 1, cap);
    }
    return out;
}

fn halton(index: u32, base: u32) f32 {
    var n = index;
    var place: f32 = 1;
    var value: f32 = 0;
    while (n != 0) : (n /= base) {
        place /= @floatFromInt(base);
        value += place * @as(f32, @floatFromInt(n % base));
    }
    return value;
}

fn shaftJitter(t: f64) [4]f32 {
    const frame: u32 = @intFromFloat(@mod(@round(t * 30), 64));
    return .{ halton(frame + 1, 2), halton(frame + 1, 3), halton(frame + 1, 5), 0 };
}

test "shaft jitter visits both Halton parities on a 30 Hz clock and repeats within a tick" {
    const times = [_]f32{ 0, 1.0 / 30.0, 2.0 / 30.0, 3.0 / 30.0 };
    for (times, [_]f32{ 0.5, 0.25, 0.75, 0.125 }) |t, phase| {
        try std.testing.expectEqual(phase, shaftJitter(t)[0]);
    }
    try std.testing.expectEqual(shaftJitter(times[1]), shaftJitter(@as(f64, times[1]) + 0.001));
}

test "a nominated first light keeps its slot ahead of a full set of brighter lights" {
    var lights: [fog_max_lights + 1]hooks.Light = @splat(.{ .position = .{ 0, 0.8, 0 }, .range = 6, .intensity = 2 });
    lights[0].position[0] = 1;
    lights[0].intensity = 0.1;
    const ranked = selectLights(&lights, .{ 0, 0 }, 12, 0, 2.4);
    const priority = selectFogLights(&lights, .{ 0, 0 }, 12, 0, 2.4, true);
    try std.testing.expectEqual(@as(u32, fog_max_lights), priority.count);
    try std.testing.expectEqual(@as(f32, 0), ranked.lights[0].pos[0]);
    try std.testing.expectEqual(@as(f32, 1), priority.lights[0].pos[0]);
    try std.testing.expectEqual(@as(f32, 0), priority.lights[1].pos[0]);

    for ([_]f32{ 40, std.math.nan(f32) }) |x| {
        lights[0].position[0] = x;
        const normal = selectLights(&lights, .{ 0, 0 }, 12, 0, 2.4);
        const nominated = selectFogLights(&lights, .{ 0, 0 }, 12, 0, 2.4, true);
        try std.testing.expectEqualDeep(normal, nominated);
    }
}

/// Compare support intervals of the ranged cone and the slab along the vertical and horizontal directions.
fn spotReachesSlab(light: FogLight, range: f32, from_base: [3]f32, radius: f32, height: f32) bool {
    const cos_outer = -light.col[3] / light.axis[3];
    const sin_outer = @sqrt(@max(0, 1 - cos_outer * cos_outer));
    const horiz = std.math.hypot(from_base[0], from_base[2]);
    if (from_base[1] > height and from_base[1] - height > coneReach(-light.axis[1], cos_outer, sin_outer, range)) return false;
    if (from_base[1] < 0 and -from_base[1] > coneReach(light.axis[1], cos_outer, sin_outer, range)) return false;
    if (horiz <= radius) return true;
    const toward = -(from_base[0] / horiz * light.axis[0] + from_base[2] / horiz * light.axis[2]);
    const across = horiz - radius;
    if (across > coneReach(toward, cos_outer, sin_outer, range)) return false;
    // Outside both the rim and the height interval, the normal at the nearest corner separates more tightly.
    const vertical = std.math.clamp(from_base[1], 0, height) - from_base[1];
    const distance = std.math.hypot(across, vertical);
    const axis_dot = (across * toward + vertical * light.axis[1]) / distance;
    return distance <= coneReach(axis_dot, cos_outer, sin_outer, range);
}

fn coneReach(dot: f32, cos_outer: f32, sin_outer: f32, range: f32) f32 {
    if (dot >= cos_outer) return range;
    return range * @max(0, dot * cos_outer + @sqrt(@max(0, 1 - dot * dot)) * sin_outer);
}

/// The renderer's record of a light (scene3d.zig `buildLighting`) without the shadow slice.
fn fogLight(l: *const hooks.Light, tint: [3]f32) FogLight {
    var out: FogLight = .{ .pos = .{ l.position[0], l.position[1], l.position[2], 1 / l.range }, .col = .{ tint[0], tint[1], tint[2], 0 } };
    if (l.kind == .spot) {
        const outer = if (std.math.isFinite(l.outer_angle)) std.math.clamp(l.outer_angle, 0.02, 1.5) else 0.6; // lights3d.max_spot_angle
        const inner = if (std.math.isFinite(l.inner_angle)) std.math.clamp(l.inner_angle, 0, outer - 0.005) else outer * 0.5;
        const cos_o = @cos(outer);
        const scale = 1 / @max(@cos(inner) - cos_o, 1e-4);
        const len2 = l.direction[0] * l.direction[0] + l.direction[1] * l.direction[1] + l.direction[2] * l.direction[2];
        var dir: [3]f32 = .{ 0, -1, 0 };
        if (len2 > 1e-12 and std.math.isFinite(len2)) {
            const inv = 1 / @sqrt(len2);
            dir = .{ l.direction[0] * inv, l.direction[1] * inv, l.direction[2] * inv };
        }
        out.col[3] = -cos_o * scale;
        out.axis = .{ dir[0], dir[1], dir[2], scale };
    }
    return out;
}

/// Whether a scene with these (sanitised) settings draws through the FX pipelines.
pub fn fxActive(f: GroundFog3d, has_field: bool, picked: u32) bool {
    return f.idle_morph > 0 or carveThinning(f, has_field) or (f.flow > 0 and has_field) or ((f.light_diffuse > 0 or f.light_glow > 0 or f.light_bowls > 0) and picked > 0);
}

fn carveThinning(f: GroundFog3d, has_field: bool) bool {
    return f.carve_density_power > 0 and (has_field or f.carver_count > 0);
}

pub const gfog_noise_size = 256;
/// The noise lattice's cells across the texture: the base octave and the second (twice as fine), as FastNoiseLite's 2-octave fBm at
/// a frequency of 0.02 over 256 texels covers about 5 cells.
const gfog_noise_cells = 5;

/// The ground fog's seamless noise: periodic gradient noise, two octaves (the second at twice the frequency and half the weight),
/// stretched to the full 0..255 range like the Godot noise texture it replaces. Pure: the same bytes for the same `seed`.
/// `out` is `gfog_noise_size` squared bytes.
pub fn groundFogNoise(a: std.mem.Allocator, out: []u8, seed: u64) !void {
    const size = gfog_noise_size;
    std.debug.assert(out.len == size * size);
    const field = try a.alloc(f32, size * size);
    defer a.free(field);
    const cells2 = gfog_noise_cells * 2;
    const grads = try a.alloc([2]f32, gfog_noise_cells * gfog_noise_cells + cells2 * cells2);
    defer a.free(grads);
    var rng = gk_rng.Rng.init(seed);
    for (grads) |*g| {
        const angle = rng.float01() * std.math.tau;
        g.* = .{ @cos(angle), @sin(angle) };
    }
    const fade = struct {
        fn f(t: f32) f32 {
            return t * t * t * (t * (t * 6 - 15) + 10);
        }
    }.f;
    var lo: f32 = std.math.floatMax(f32);
    var hi: f32 = -std.math.floatMax(f32);
    for (0..size) |y| for (0..size) |x| {
        var sum: f32 = 0;
        for ([2]u32{ gfog_noise_cells, cells2 }, [2]usize{ 0, gfog_noise_cells * gfog_noise_cells }, [2]f32{ 1, 0.5 }) |n, base, weight| {
            const fx = @as(f32, @floatFromInt(x)) * @as(f32, @floatFromInt(n)) / size;
            const fy = @as(f32, @floatFromInt(y)) * @as(f32, @floatFromInt(n)) / size;
            const ix: u32 = @intFromFloat(@floor(fx));
            const iy: u32 = @intFromFloat(@floor(fy));
            const tx = fx - @as(f32, @floatFromInt(ix));
            const ty = fy - @as(f32, @floatFromInt(iy));
            var corner: [4]f32 = undefined;
            for (0..4) |k| {
                const cx: u32 = (ix + @as(u32, @intCast(k & 1))) % n;
                const cy: u32 = (iy + @as(u32, @intCast(k >> 1))) % n;
                const g = grads[base + cy * n + cx];
                const dx = tx - @as(f32, @floatFromInt(k & 1));
                const dy = ty - @as(f32, @floatFromInt(k >> 1));
                corner[k] = g[0] * dx + g[1] * dy;
            }
            const u = fade(tx);
            const v = fade(ty);
            const top = std.math.lerp(corner[0], corner[1], u);
            const bottom = std.math.lerp(corner[2], corner[3], u);
            sum += weight * std.math.lerp(top, bottom, v);
        }
        field[y * size + x] = sum;
        lo = @min(lo, sum);
        hi = @max(hi, sum);
    };
    const span = @max(hi - lo, 1e-6);
    for (out, field) |*o, v| o.* = @intFromFloat(@round(std.math.clamp((v - lo) / span, 0, 1) * 255));
}

/// An index buffer of `res` x `res` quads over (res + 1)^2 vertices, two counter-clockwise (seen from above) triangles each; the fog draws
/// it with `res` = `fog_tile_quads` once per visible tile. The vertex shader finds a vertex's position from its id and its tile.
pub fn groundFogIndices(a: std.mem.Allocator, res: u32) ![]u32 {
    const out = try a.alloc(u32, res * res * 6);
    const side = res + 1;
    var at: usize = 0;
    for (0..res) |gz| for (0..res) |gx| {
        const v00: u32 = @intCast(gz * side + gx);
        const v01 = v00 + side;
        const quad = [6]u32{ v00, v01, v00 + 1, v00 + 1, v01, v01 + 1 };
        @memcpy(out[at..][0..6], &quad);
        at += 6;
    };
    return out;
}

/// What `cullTiles` needs of a scene's fog and camera.
const TileView = struct {
    /// The matrix the vertex shader uses (column-major), mapping a world point to the target's clip space.
    view_proj: [16]f32,
    /// `Uniform.grid`: the mesh centre, its size in metres and its quads per side.
    origin: [2]f32,
    size: f32,
    res: u32,
    /// The disc: centre x and z, and radius.
    disc: [3]f32,
    /// The fog surface's lowest and highest world Y.
    y: [2]f32,
};

/// The tiles of a `fog_tile_quads` grid over `view.res` quads that can show fog: those whose box (the tile's rectangle between the lowest and the highest
/// the surface reaches) touches the clip volume (a box is dropped only when all its corners lie beyond one plane, so a tile on the frustum's edge is kept) and
/// whose rectangle reaches the disc (beyond its radius the fog is exactly 0; two cells of margin cover the taps a vertex reads one cell away). Writes
/// each kept tile's `x | z << 16` in row order to `ids` and returns their count. Positions use the shader's formula in the same grid coordinates, so a
/// tile's edge is the world line its neighbour's is.
fn cullTiles(ids: *[fog_max_tiles]u32, view: TileView) u32 {
    const tile: u32 = fog_tile_quads;
    const quads = std.math.clamp(view.res, 1, grid_max_quads);
    const n = (quads + tile - 1) / tile;
    const res: f32 = @floatFromInt(quads);
    const m = view.view_proj;
    var coord: [tiles_axis_max + 1][2]f32 = undefined;
    for (0..n + 1) |i| {
        const cell: f32 = @floatFromInt(@min(@as(u32, @intCast(i)) * tile, quads));
        coord[i] = .{ view.origin[0] + (cell / res - 0.5) * view.size, view.origin[1] + (cell / res - 0.5) * view.size };
    }
    // Which clip planes each corner lies outside of: six bits, left, right, bottom, top, near, far (z in 0 to w), beyond a slack of 1 % of w.
    var codes: [2][tiles_axis_max + 1][tiles_axis_max + 1]u8 = undefined;
    for (0..2) |level| for (0..n + 1) |k| for (0..n + 1) |i| {
        const x = coord[i][0];
        const z = coord[k][1];
        const y = view.y[level];
        const cx = m[0] * x + m[4] * y + m[8] * z + m[12];
        const cy = m[1] * x + m[5] * y + m[9] * z + m[13];
        const cz = m[2] * x + m[6] * y + m[10] * z + m[14];
        const cw = m[3] * x + m[7] * y + m[11] * z + m[15];
        const tol = 0.01 * @abs(cw);
        var code: u8 = 0;
        if (cx + cw < -tol) code |= 1;
        if (cw - cx < -tol) code |= 2;
        if (cy + cw < -tol) code |= 4;
        if (cw - cy < -tol) code |= 8;
        if (cz < -tol) code |= 16;
        if (cw - cz < -tol) code |= 32;
        codes[level][k][i] = code;
    };
    const reach = view.disc[2] + 2 * view.size / res;
    var count: u32 = 0;
    for (0..n) |k| for (0..n) |i| {
        const dx = @max(coord[i][0] - view.disc[0], 0, view.disc[0] - coord[i + 1][0]);
        const dz = @max(coord[k][1] - view.disc[1], 0, view.disc[1] - coord[k + 1][1]);
        if (dx * dx + dz * dz > reach * reach) continue;
        var all: u8 = 0xff;
        for (0..2) |level| all &= codes[level][k][i] & codes[level][k][i + 1] & codes[level][k + 1][i] & codes[level][k + 1][i + 1];
        if (all != 0) continue;
        ids[count] = @as(u32, @intCast(i)) | @as(u32, @intCast(k)) << 16;
        count += 1;
    };
    return count;
}

/// Every tile of the grid, in `cullTiles`' order (`GroundFogEffect.no_cull`).
fn allTiles(ids: *[fog_max_tiles]u32, res: u32) u32 {
    const n = (std.math.clamp(res, 1, grid_max_quads) + fog_tile_quads - 1) / fog_tile_quads;
    var count: u32 = 0;
    for (0..n) |k| for (0..n) |i| {
        ids[count] = @as(u32, @intCast(i)) | @as(u32, @intCast(k)) << 16;
        count += 1;
    };
    return count;
}

/// The highest the fog surface reaches: the lift of `ground-fog.vert` above `base_y` plus the height times the hills' and coverage's at most 1.2 and
/// the carve's `1 - carved`, which clamps to 2: a disturbance texture can pile fog (R below 0), a carver cannot (it only carves, 0 to 1).
fn tileTop(f: *const Uniform, piled: bool) f32 {
    return f.look[1] + 0.02 + f.look[0] * 1.2 * @as(f32, if (piled) 2.0 else 1.0);
}

/// An orthographic camera looking straight down at the world rectangle `x0..x1`, `z0..z1` (column-major, reversed-Z over Y 0 to 20).
fn orthoDown(x0: f32, x1: f32, z0: f32, z1: f32) [16]f32 {
    var m: [16]f32 = @splat(0);
    m[0] = 2 / (x1 - x0);
    m[12] = -(x1 + x0) / (x1 - x0);
    m[9] = 2 / (z1 - z0);
    m[13] = -(z1 + z0) / (z1 - z0);
    m[6] = -1.0 / 20.0;
    m[14] = 1;
    m[15] = 1;
    return m;
}

fn tileRect(view: TileView, id: u32) [4]f32 {
    const tile: u32 = fog_tile_quads;
    const res: f32 = @floatFromInt(view.res);
    const lo = [2]u32{ (id & 0xffff) * tile, (id >> 16) * tile };
    var r: [4]f32 = undefined;
    for (0..2) |a| {
        const c0: f32 = @floatFromInt(@min(lo[a], view.res));
        const c1: f32 = @floatFromInt(@min(lo[a] + tile, view.res));
        r[a] = view.origin[a] + (c0 / res - 0.5) * view.size;
        r[a + 2] = view.origin[a] + (c1 / res - 0.5) * view.size;
    }
    return r;
}

fn testView(m: [16]f32, radius: f32) TileView {
    return .{ .view_proj = m, .origin = .{ 0, 0 }, .size = 48, .res = 256, .disc = .{ 0, 0, radius }, .y = .{ 0.02, 1.22 } };
}

test "the tile cull drops tiles out of view and keeps one straddling the frustum's edge" {
    var ids: [fog_max_tiles]u32 = undefined;
    // 256 quads over 48 m: a tile is 3 m, tile column c spans x = -24 + 3c to -21 + 3c.
    const view = testView(orthoDown(-4.4, 4.4, -4.4, 4.4), 24);
    const n = cullTiles(&ids, view);
    try std.testing.expect(n > 0 and n < 16 * 16 / 4);
    var seen: [16 * 16]bool = @splat(false);
    for (ids[0..n]) |id| {
        const r = tileRect(view, id);
        // Kept tiles reach into the view (a margin of 1 % of the view's half width is allowed)...
        try std.testing.expect(r[2] >= -4.4 - 0.1 and r[0] <= 4.4 + 0.1 and r[3] >= -4.4 - 0.1 and r[1] <= 4.4 + 0.1);
        seen[(id >> 16) * 16 + (id & 0xffff)] = true;
    }
    // ...and every tile that reaches into the view is kept, including the ones the edge cuts through (column 6 spans -6 to -3, cut at -4.4).
    for (0..16) |k| for (0..16) |i| {
        const x0 = -24.0 + 3.0 * @as(f32, @floatFromInt(i));
        const z0 = -24.0 + 3.0 * @as(f32, @floatFromInt(k));
        const inside = x0 + 3 > -4.4 and x0 < 4.4 and z0 + 3 > -4.4 and z0 < 4.4;
        if (inside) try std.testing.expect(seen[k * 16 + i]);
    };
    try std.testing.expect(seen[6 * 16 + 6] and seen[9 * 16 + 9]);
    try std.testing.expect(!seen[0] and !seen[15 * 16 + 15] and !seen[7 * 16 + 12]);
}

test "a camera looking at the whole disc keeps every tile the disc reaches and no tile beyond it" {
    var ids: [fog_max_tiles]u32 = undefined;
    const view = testView(orthoDown(-30, 30, -30, 30), 11);
    const n = cullTiles(&ids, view);
    var kept: [16 * 16]bool = @splat(false);
    for (ids[0..n]) |id| kept[(id >> 16) * 16 + (id & 0xffff)] = true;
    var reached: u32 = 0;
    for (0..16) |k| for (0..16) |i| {
        const r = tileRect(view, @intCast(i | k << 16));
        const dx = @max(r[0], 0, -r[2]);
        const dz = @max(r[1], 0, -r[3]);
        const d = @sqrt(dx * dx + dz * dz);
        if (d < 11) {
            try std.testing.expect(kept[k * 16 + i]); // the disc reaches it
            reached += 1;
        } else if (d > 11 + 2 * 48.0 / 256.0 + 0.01) {
            try std.testing.expect(!kept[k * 16 + i]); // beyond the radius and the margin
        }
    };
    try std.testing.expect(reached > 0 and n >= reached and n < 16 * 16);
    // With the disc as wide as the grid every tile of a view that sees all of them is kept.
    try std.testing.expectEqual(@as(u32, 16 * 16), cullTiles(&ids, testView(orthoDown(-30, 30, -30, 30), 40)));
}

test "the tile cull bounds each tile by the fog's height and by the depth range" {
    var ids: [fog_max_tiles]u32 = undefined;
    // A camera looking along +z at a band of heights: x spans the grid, y 10 to 11, so no fog at 0 to 1.22 m is in view...
    var m: [16]f32 = @splat(0);
    m[0] = 1.0 / 30.0;
    m[5] = 2.0;
    m[13] = -21;
    m[10] = 1.0 / 60.0;
    m[14] = 0.5;
    m[15] = 1;
    var view = testView(m, 40);
    try std.testing.expectEqual(@as(u32, 0), cullTiles(&ids, view));
    // ...and a surface that reaches into it is kept.
    view.y[1] = 10.5;
    try std.testing.expectEqual(@as(u32, 16 * 16), cullTiles(&ids, view));
    // Beyond the far plane (clip z over w) nothing is kept.
    m[14] = 1.5;
    view.view_proj = m;
    try std.testing.expectEqual(@as(u32, 0), cullTiles(&ids, view));
}

test "tiles past the grid's edge exist for a resolution that is no multiple of the tile, and the list holds the largest grid" {
    var ids: [fog_max_tiles]u32 = undefined;
    var view = testView(orthoDown(-30, 30, -30, 30), 40);
    view.res = 50; // 4 tiles of 16 a side: the last holds 2 quads
    try std.testing.expectEqual(@as(u32, 16), cullTiles(&ids, view));
    view.res = 0; // clamped to 1..512, never an empty or overlong grid
    try std.testing.expectEqual(@as(u32, 1), cullTiles(&ids, view));
    view.res = 100000;
    try std.testing.expectEqual(@as(u32, fog_max_tiles), cullTiles(&ids, view));
    view.res = grid_max_quads;
    try std.testing.expectEqual(@as(u32, fog_max_tiles), cullTiles(&ids, view));
    try std.testing.expectEqual(@as(u32, fog_max_tiles), allTiles(&ids, grid_max_quads));
}


/// The pipelines of a MOTION fog's frame: the mesh fragment that shows the baked shape, and the bake (with the shafts or not).
const Baked = struct { mesh: *sdl.SDL_GPUGraphicsPipeline, bake: *sdl.SDL_GPUGraphicsPipeline, shafts: bool, targets: [2]*sdl.SDL_GPUTexture };

/// The bake's targets: the layer depth, the density and the floor fade in the first, the lit colour in the second. Both are `bake_size` square;
/// a frame bakes the part it needs.
const bake_format = hooks.hdr_format;
const bake_size = 512;

/// Where and how finely a frame bakes: the world rectangle of the drawn tiles from `min`, in texels of `texel` metres, `size` of them a side
/// (`bake_size` at most). A tile is 32 texels a side, fewer when the whole grid would not fit, so the texels sit on the grid's lattice and keep their size
/// whatever the cull leaves, and the baked detail does not swim. The rectangle has one texel of margin.
const BakeExtent = struct {
    min: [2]f32,
    texel: f32,
    size: [2]u32,
    /// Texels along a tile.
    per_tile: u32,
};

fn bakeExtent(view: TileView, ids: []const u32) BakeExtent {
    std.debug.assert(ids.len > 0);
    var lo: [2]f32 = .{ std.math.floatMax(f32), std.math.floatMax(f32) };
    var hi: [2]f32 = .{ -std.math.floatMax(f32), -std.math.floatMax(f32) };
    for (ids) |id| {
        const r = tileRect(view, id);
        lo = .{ @min(lo[0], r[0]), @min(lo[1], r[1]) };
        hi = .{ @max(hi[0], r[2]), @max(hi[1], r[3]) };
    }
    const tile_m = @as(f32, fog_tile_quads) * view.size / @as(f32, @floatFromInt(std.math.clamp(view.res, 1, grid_max_quads)));
    const per_side = (std.math.clamp(view.res, 1, grid_max_quads) + fog_tile_quads - 1) / fog_tile_quads;
    const per_tile = @min(32, std.math.floorPowerOfTwo(u32, bake_size / per_side));
    const texel = tile_m / @as(f32, @floatFromInt(per_tile));
    var size: [2]u32 = undefined;
    for (&size, lo, hi) |*n, a_, b_| n.* = std.math.clamp(@as(u32, @intFromFloat(@ceil((b_ - a_) / texel - 0.01))), 1, bake_size);
    // One texel of margin all round, which the tile quads cover too, so a bilinear tap at the edge of a drawn tile finds baked texels and not those of a
    // tile the cull dropped. A bake as large as the target is the whole grid, with nothing past its edge to tap.
    if (size[0] + 2 <= bake_size and size[1] + 2 <= bake_size) {
        lo = .{ lo[0] - texel, lo[1] - texel };
        size = .{ size[0] + 2, size[1] + 2 };
    }
    return .{ .min = lo, .texel = texel, .size = size, .per_tile = per_tile };
}

/// A scene's ground fog as `accept` built it (all that does not depend on the target): the record the renderer keeps for the frame.
const Record = struct {
    frag: Uniform,
    resolution: u32,
    ordinal: u32,
    shadows: bool,
    fx: bool = false,
    motion: bool = false,
    field: ?Texture = null,
    pixel_origin: ?[2]i32 = null,
};
const fx_offset = std.mem.alignForward(usize, @sizeOf(Record), 16);
const motion_offset = fx_offset + @sizeOf(FxBlock);
const fx_pipeline = 2;
const shaft_pipeline = 4;
/// The MOTION fog: the mesh fragment that shows the baked shape, then the bake's three pipelines (plain, shadowed, shafts).
const baked_pipeline = 5;
const bake_pipeline = 6;
const bake_shaft_pipeline = 8;
const pipeline_count = 9;
const shaft_bit: u16 = 1 << shaft_pipeline;
const bake_shaft_bit: u16 = 1 << bake_shaft_pipeline;
/// The pipelines a MOTION fog needs: its mesh fragment and the bake that is shadowed (`plain` 1) or not.
fn motionMask(plain: u4) u16 {
    return (@as(u16, 1) << baked_pipeline) | (@as(u16, 1) << (bake_pipeline + plain));
}

test "the FX uniform carries the glow limit only with lighting" {
    const a = std.testing.allocator;
    var g = GroundFogEffect.init(a);
    defer g.deinit();
    var bytes: std.ArrayListAligned(u8, .@"16") = .empty;
    defer bytes.deinit(a);
    const out: hooks.PayloadWriter = .{ .list = &bytes, .a = a };
    const lamp: hooks.Light = .{ .position = .{ 0, 0.8, 0 }, .range = 2, .intensity = 1 };
    const field: GroundFogField = .{ .texture = .{ .handle = @ptrFromInt(1), .width = 1, .height = 1 }, .rect = .{ -1, -1, 1, 1 } };
    var fog: GroundFog3d = .{ .field = field, .flow = 1 };
    var scene = std.mem.zeroes(hooks.SceneParams);
    for ([_]f32{ 0, 0.82 }) |limit| {
        fog.glow_max = limit;
        for (0..3) |mode| {
            bytes.clearRetainingCapacity();
            fog.light_glow = if (mode == 0) 0 else 1;
            scene.lights = if (mode == 1) &.{} else (&lamp)[0..1];
            _ = try GroundFogEffect.accept(&g, &fog, &scene, out);
            const block = hooks.payloadAs(FxBlock, bytes.items[fx_offset..]);
            try std.testing.expectEqual(if (mode == 2) limit else 0, block.phase[3]);
        }
    }
}

/// The two phase ages and the second phase's blend weight.
fn flowPhases(t: f64, period: f64) struct { a: f32, b: f32, blend: f32 } {
    const turns = t / period;
    const a = turns - @floor(turns);
    const b = (turns + 0.5) - @floor(turns + 0.5);
    return .{ .a = @floatCast(a), .b = @floatCast(b), .blend = @floatCast(@abs(2 * a - 1)) };
}

test "flow phases reset only at zero weight and the blended ages are continuous" {
    const period = 1.6;
    const eps = 0.00001;
    const a = flowPhases(period, period);
    const b = flowPhases(period * 0.5, period);
    try std.testing.expectEqual(@as(f32, 0), a.a);
    try std.testing.expectEqual(@as(f32, 0), 1 - a.blend);
    try std.testing.expectEqual(@as(f32, 0), b.b);
    try std.testing.expectEqual(@as(f32, 0), b.blend);
    for ([_]f64{ period * 0.5, period }) |wrap| {
        const l = flowPhases(wrap - eps, period);
        const r = flowPhases(wrap + eps, period);
        try std.testing.expectApproxEqAbs(l.a * (1 - l.blend) + l.b * l.blend, r.a * (1 - r.blend) + r.b * r.blend, 0.0001);
    }
}
/// One slot's pipelines: plain, shadowed, FX, shadowed FX, shafts, the MOTION mesh fragment and the three bakes.
const PipeSet = struct {
    format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
    pipes: [pipeline_count]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    failed_fx: u16 = 0,

    fn release(set: *PipeSet, device: hooks.Device) void {
        for (&set.pipes) |*h| {
            if (h.*) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
            h.* = null;
        }
    }
};

/// Per-frame counts of fog scenes, drawn tiles, FX draws, and `fx_fallbacks` for shafts falling back to FX or plain fog and FX falling back to plain fog.
/// The light counts cover scenes with positive diffuse or glow gains and count submitted, selected (up to `fog_max_lights` per scene),
/// and discarded lights. `fx_prepare_failures` counts individual FX pipeline creation failures during pre-warm over the effect's lifetime.
pub const Stats = struct {
    scenes: u32 = 0,
    /// Always 0 since 0.1.2: the grid is always drawn indexed, as tiles (kept for source compatibility).
    unindexed: u32 = 0,
    /// Tiles drawn this frame, summed over the scenes: the tiles of the grid that touch the view and the disc.
    tiles_drawn: u32 = 0,
    /// Tiles of the grids of the scenes that drew (`ceil(resolution / fog_tile_quads)^2` each), for the share the cull dropped.
    tiles_total: u32 = 0,
    /// Quads the drawn tiles hold (`tiles_drawn * fog_tile_quads^2`); tiles on the grid's far edge hold some past it, which collapse.
    quads_drawn: u32 = 0,
    /// Texels of the tiles the MOTION fog's bake drew this frame, counted as whole tiles and summed over the scenes (the target holds `bake_size` squared at most; a quad a tile also covers a texel of margin).
    bake_texels: u32 = 0,
    fx_scenes: u32 = 0,
    lights_considered: u32 = 0,
    lights_selected: u32 = 0,
    lights_dropped: u32 = 0,
    fx_fallbacks: u32 = 0,
    shaft_scenes: u32 = 0,
    shadow_lights_selected: u32 = 0,
    fx_prepare_failures: u32 = 0,
    /// Always 0 since 0.1.2: there are no per-resolution index buffers to fail to build (kept for source compatibility).
    grid_build_failures: u32 = 0,
    /// Scenes this frame whose requested texture-driven detail could not draw because the atlas was unavailable.
    detail_unprepared: u32 = 0,
    /// Lifetime count of failed detail-atlas builds. A detail prewarm retries the upload.
    detail_prepare_failures: u32 = 0,
    /// Lifetime count of failed builds of the MOTION fog's bake targets. A `prepare` retries them; until then the MOTION fog draws as the FX fog.
    bake_prepare_failures: u32 = 0,
};

/// What `draw` has already unwrapped for the bake: the noise, the disturbance and the detail atlas, and the repeat and clamp samplers.
const BakeInputs = struct { noise: *sdl.SDL_GPUTexture, disturb: *sdl.SDL_GPUTexture, detail: *sdl.SDL_GPUTexture, repeat: *sdl.SDL_GPUSampler, clamped: *sdl.SDL_GPUSampler };

/// Draws the bake of a MOTION fog: one quad per visible tile (`tiles`) over `extent` texels of the two bake targets, in a render pass of its own (`fog_shape`
/// in GPU pass timing). The targets are cleared, so a texel of a tile the cull dropped reads as no fog. False when the pass could not begin, and the scene
/// then shows without fog.
fn bakeShape(p: *const hooks.PassParams, b: Baked, uniform: *const UniformMotion, shafts: ?*const ShaftBlock, extent: BakeExtent, tiles: *align(16) const [fog_max_tiles]u32, tile_count: u32, in: BakeInputs, lit: bool) bool {
    const timing = gpu.gpu_timing.scope(p.cmd, .fog_shape);
    defer timing.end();
    const targets = [2]sdl.SDL_GPUColorTargetInfo{
        .{ .texture = b.targets[0], .load_op = sdl.SDL_GPU_LOADOP_CLEAR, .store_op = sdl.SDL_GPU_STOREOP_STORE },
        .{ .texture = b.targets[1], .load_op = sdl.SDL_GPU_LOADOP_CLEAR, .store_op = sdl.SDL_GPU_STOREOP_STORE },
    };
    const pass = sdl.SDL_BeginGPURenderPass(p.cmd, &targets, 2, null) orelse return false;
    defer sdl.SDL_EndGPURenderPass(pass);
    const w: f32 = @floatFromInt(extent.size[0]);
    const h: f32 = @floatFromInt(extent.size[1]);
    sdl.SDL_SetGPUViewport(pass, &.{ .x = 0, .y = 0, .w = w, .h = h, .min_depth = 0, .max_depth = 1 });
    sdl.SDL_SetGPUScissor(pass, &.{ .x = 0, .y = 0, .w = @intCast(extent.size[0]), .h = @intCast(extent.size[1]) });
    sdl.SDL_BindGPUGraphicsPipeline(pass, b.bake);
    sdl.SDL_PushGPUVertexUniformData(p.cmd, 0, uniform, @sizeOf(UniformMotion));
    sdl.SDL_PushGPUVertexUniformData(p.cmd, 1, tiles, @sizeOf(@TypeOf(tiles.*))); // the whole block, as Metal wants
    if (b.shafts) {
        const full: UniformMotionShafts = .{ .motion = uniform.*, .shafts = shafts.?.* };
        sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &full, @sizeOf(UniformMotionShafts));
    } else {
        sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, uniform, @sizeOf(UniformMotion));
    }
    var bindings: [4]sdl.SDL_GPUTextureSamplerBinding = .{
        .{ .texture = in.noise, .sampler = in.repeat },
        .{ .texture = in.disturb, .sampler = in.clamped },
        .{ .texture = in.detail, .sampler = in.clamped },
        undefined,
    };
    if (lit) bindings[3] = .{ .texture = p.lit.?.atlas, .sampler = p.lit.?.atlas_sampler };
    sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, if (lit) 4 else 3);
    if (lit) sdl.SDL_BindGPUFragmentStorageBuffers(pass, 0, &p.lit.?.lights, 1);
    sdl.SDL_DrawGPUPrimitives(pass, 6, tile_count, 0, 0);
    return true;
}

/// The ground fog effect: owns the noise texture, the samplers, the tile index buffer and the pipelines. **One per drawer** (its objects belong to one GPU
/// device: `ensure` asserts the device does not change, and `stats` answers for that drawer only); it must not
/// move once a frame holds `effect()` or after `listenFormats`. `prepare` builds everything ahead of the first frame; without it the first fogged frame builds it at the
/// frame boundary.
pub const GroundFogEffect = struct {
    a: std.mem.Allocator,
    device: ?hooks.Device = null,
    prepared_drawer: ?*gpu.Drawer = null,
    listened_owner: ?*anyopaque = null,
    /// The pipelines some frame has needed (bit `k` of `PipeSet.pipes`), and what `ensure` built: the noise texture, the 1 x 1
    /// disturbance texture a simulation will replace, the samplers and the tile index buffer (all together or not at all).
    mask: u16 = 0,
    tile_indices: ?*sdl.SDL_GPUBuffer = null,
    noise: ?*sdl.SDL_GPUTexture = null,
    detail: ?*sdl.SDL_GPUTexture = null,
    /// The MOTION fog's bake targets (`bake_format`, `bake_size` square): the layer depth, density and floor fade, then the lit colour.
    bake: [2]?*sdl.SDL_GPUTexture = @splat(null),
    /// The bake targets failed to build and `prepare` has not asked again: a frame does not retry.
    bake_failed: bool = false,
    preparing_detail: bool = false,
    zero: ?*sdl.SDL_GPUTexture = null,
    /// Repeat and clamp, both linear.
    samplers: [2]?*sdl.SDL_GPUSampler = @splat(null),
    /// The pipelines by the renderer's slot (`EnsureParams.formats`).
    sets: [3]PipeSet = @splat(.{}),
    /// `prepare` is running: a pipeline that fails to build then fails that call.
    preparing: bool = false,
    counted: u64 = 0,
    counts: Stats = .{},
    drawn: u64 = 0,
    drawn_overflow: std.ArrayList(u64) = .empty,
    /// Draws every tile of the grid, with no view or disc cull: the picture the cull must leave as it is (the tests' and the demo's check).
    no_cull: bool = false,
    inject_fx_failures: if (builtin.is_test) u32 else void = if (builtin.is_test) 0 else {},

    pub fn init(a: std.mem.Allocator) GroundFogEffect {
        return .{ .a = a };
    }

    /// Frees the GPU objects. Wait for the drawer first (`Drawer.wait`): frames in flight may still use them.
    pub fn deinit(g: *GroundFogEffect) void {
        std.debug.assert(g.listened_owner == null or g.listened_owner == @as(*anyopaque, g));
        g.unlistenFormats();
        if (g.device) |device| {
            for (&g.sets) |*set| set.release(device);
            for (g.samplers) |s| if (s) |x| sdl.SDL_ReleaseGPUSampler(device.handle, x);
            if (g.noise) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            if (g.detail) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            for (g.bake) |t| if (t) |x| sdl.SDL_ReleaseGPUTexture(device.handle, x);
            if (g.zero) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            if (g.tile_indices) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
        }
        g.drawn_overflow.deinit(g.a);
        g.* = undefined;
    }

    /// The effect to list in `Scene3d.effects`. `settings` must stay valid until the `addScene` that takes it has returned.
    pub fn effect(g: *GroundFogEffect, settings: *const GroundFog3d) gpu.SceneEffect3d {
        return .{ .owner = g, .settings = settings, .tag = hooks.typeTag(GroundFog3d), .vtable = &vtable };
    }

    /// This frame's counters and the lifetime preparation failure counters.
    pub fn stats(g: *const GroundFogEffect, drawer: *const gpu.Drawer) Stats {
        if (g.device) |d| if (d.handle != drawer.device.handle) return .{};
        return if (g.counted == drawer.scene3dStats().frame) g.counts else .{
            .fx_prepare_failures = g.counts.fx_prepare_failures,
            .detail_prepare_failures = g.counts.detail_prepare_failures,
            .bake_prepare_failures = g.counts.bake_prepare_failures,
        };
    }

    /// Builds what scenes with this effect need, now: the noise texture, the tile index buffer and the pipelines (with the sun shadow when
    /// `hint.shadows`; call `prepareLights` for its atlas), so the first
    /// fogged frame creates nothing (docs/3d.md "Ground fog (G3-4d)"). It calls `prepare3d` first. Opt in with `listenFormats` to pre-warm formats built later.
    /// Without a listener, call `prepare` again after the swapchain format is known if the first call ran before the window's first frame.
    /// Frame boundary only (`error.Scene3dPreparedWhileComposing`); idempotent;
    /// a no-op on a headless drawer. Failed optional FX pipelines are counted in `stats` and retried when their target format changes.
    pub fn prepare(g: *GroundFogEffect, drawer: *gpu.Drawer, hint: GroundFogHint) PrepareError!void {
        std.debug.assert(g.prepared_drawer == null or g.prepared_drawer == drawer);
        if (drawer.headless) {
            g.prepared_drawer = drawer;
            return;
        }
        g.mask |= if (hint.shadows) 3 else 1;
        if (hint.fx or hint.shafts or hint.motion) g.mask |= if (hint.shadows) 12 else 4;
        if (hint.shafts) g.mask |= shaft_bit;
        if (hint.motion) {
            g.mask |= motionMask(0);
            if (hint.shadows) g.mask |= motionMask(1);
            if (hint.shafts) g.mask |= bake_shaft_bit;
        }
        g.preparing_detail = hint.detail;
        g.preparing = true;
        defer {
            g.preparing = false;
            g.preparing_detail = false;
        }
        try drawer.prepareSceneEffect(g, ensure, hint.viewport);
        g.prepared_drawer = drawer;
    }

    /// After `prepare`, opt in to pre-warming this effect's known variants when the drawer announces a format.
    /// `ensure` stays authoritative. After `Drawer.warm` with `swapchain_format` and no frame, an offscreen render may still poll an older
    /// scene3d swapchain format. Rebuilding that slot can waste the pre-warm. The offscreen target still draws with its own format.
    /// Keep this object at a stable address and the drawer alive until `deinit` or `unlistenFormats`.
    /// Frame boundary only. Returns the drawer's registration errors. Registering twice is a no-op.
    pub fn listenFormats(g: *GroundFogEffect) !void {
        std.debug.assert(g.prepared_drawer != null);
        if (g.listened_owner != null) return;
        const owner: *anyopaque = g;
        try g.prepared_drawer.?.addFormatListener(.{ .owner = owner, .notify = notifyFormats });
        g.listened_owner = owner;
    }

    /// Unregisters the listener and keeps the cached pipelines. Safe to call more than once.
    pub fn unlistenFormats(g: *GroundFogEffect) void {
        const owner = g.listened_owner orelse return;
        std.debug.assert(owner == @as(*anyopaque, g));
        g.prepared_drawer.?.removeFormatListener(owner);
        g.listened_owner = null;
    }

    fn notifyFormats(owner: *anyopaque, p: *const gpu.hook.FormatChange) gpu.hook.Error!void {
        const g: *GroundFogEffect = @ptrCast(@alignCast(owner));
        var first_error: ?gpu.hook.Error = null;
        for (p.formats, 0..) |format, i| {
            if (!p.slotBuilt(i)) continue;
            g.ensureSlot(p.device, &g.sets[i], format, true) catch |err| {
                if (first_error == null) first_error = gpu.hook.narrow(err);
            };
        }
        if (first_error) |err| return err;
    }

    /// The number of cached pipelines across all target slots.
    pub fn pipelineCount(g: *const GroundFogEffect) u32 {
        var n: u32 = 0;
        for (g.sets) |set| {
            for (set.pipes) |pipe| n += @intFromBool(pipe != null);
        }
        return n;
    }

    fn count(g: *GroundFogEffect, frame: u64) *Stats {
        if (g.counted != frame) {
            g.counted = frame;
            g.counts = .{
                .fx_prepare_failures = g.counts.fx_prepare_failures,
                .detail_prepare_failures = g.counts.detail_prepare_failures,
                .bake_prepare_failures = g.counts.bake_prepare_failures,
            };
            g.drawn = 0;
            g.drawn_overflow.clearRetainingCapacity();
        }
        return &g.counts;
    }

    const vtable: hooks.VTable = .{ .tag = hooks.typeTag(GroundFog3d), .accept = accept, .ensure = ensure, .draw = draw };

    /// The settings sanitised and turned into the fog pass's uniform (the target's size and the lit fields are filled at draw).
    fn accept(owner: *anyopaque, settings: *const anyopaque, p: *const hooks.SceneParams, out: hooks.PayloadWriter) gpu.hook.AcceptError!?hooks.Needs {
        const g: *GroundFogEffect = @ptrCast(@alignCast(owner));
        var f = @as(*const GroundFog3d, @ptrCast(@alignCast(settings))).sanitized();
        if (!(f.density > 0 and f.fog_height > 0)) return null;
        const st = g.count(p.frame);
        const ordinal = st.scenes;
        if (ordinal >= 64 and ordinal % 64 == 0) try g.drawn_overflow.append(g.a, 0);
        st.scenes += 1;
        var spatial_detail = f.billow_strength > 0 or f.self_shading > 0 or f.edge_erosion > 0 or f.wisps > 0;
        if (g.detail == null and (spatial_detail or f.alpha_dither > 0)) {
            st.detail_unprepared += 1;
            spatial_detail = false;
            f.billow_strength = 0;
            f.self_shading = 0;
            f.edge_erosion = 0;
            f.wisps = 0;
            f.alpha_dither = 0;
        }
        const t: f64 = f.time;
        const seed: f64 = @floatFromInt(f.seed % 65536);
        const size = f.radius * 2;
        const texel = size / @as(f32, @floatFromInt(f.resolution));
        // The mesh follows the player snapped to a texel, so the grid vertices sit still in the world.
        const origin: [2]f32 = .{ @floor(f.center[0] / texel) * texel, @floor(f.center[1] / texel) * texel };
        // The noise offsets stay in 0..1 (the texture repeats): a day of play must not cost the low bits.
        const wind_x = f.wind[0] * t;
        const wind_z = f.wind[1] * t;
        const coherent_wind = f.idle_morph > 0;
        const detail_wind_x = if (coherent_wind) wind_x / f.hill_scale else 0;
        const detail_wind_z = if (coherent_wind) wind_z / f.hill_scale else 0;
        const hills: [4]f32 = .{
            @floatCast(@mod(wind_x + seed * 0.1237, 1.0)),
            @floatCast(@mod(wind_z + seed * 0.3891, 1.0)),
            @floatCast(@mod((if (coherent_wind) 1.7 * wind_x else -wind_z * f.morph_speed * 10) + seed * 0.5113, 1.0)),
            @floatCast(@mod((if (coherent_wind) 1.7 * wind_z else wind_x * f.morph_speed * 10) + seed * 0.7757, 1.0)),
        };
        const cover_drift: [2]f32 = .{
            @floatCast(@mod(f.coverage_drift[0] * t + seed * 0.2371 + detail_wind_x * f.coverage_scale, 1.0)),
            @floatCast(@mod(f.coverage_drift[1] * t + seed * 0.6113 + detail_wind_z * f.coverage_scale, 1.0)),
        };
        var rec: Record = .{
            .frag = .{
                .grid = .{ origin[0], origin[1], size, @floatFromInt(f.resolution) },
                .look = .{ f.fog_height, f.base_y, f.hill_scale, f.coverage_scale },
                .drift = hills,
                .cover = .{ cover_drift[0], cover_drift[1], f.coverage_cutoff, f.coverage_softness },
                .disc = .{ f.center[0], f.center[1], f.radius, f.edge_softness },
                .tint = .{ f.color[0], f.color[1], f.color[2], f.density },
                .shading = .{ f.lighting, f.ground_softness, f.camera_fade, 0 },
                .eye = p.scene.camera,
                .fwd = .{ p.forward[0], p.forward[1], p.forward[2], 0 },
                .clip_map = p.clip_map,
                .screen = .{ 0, 0, 0, @floatFromInt(f.carver_count) },
                .sun = p.scene.sun_dir,
                .sun_color = p.scene.sun_color,
                .sky = p.scene.sky,
                .ground = p.scene.ground,
                .cfog = p.cfog,
            },
            .resolution = f.resolution,
            .ordinal = ordinal,
            .shadows = f.shadows and p.scene.sun_dir[3] != 0,
            .pixel_origin = f.world_pixel_origin,
        };
        rec.frag.detail = .{ f.billow_strength, f.self_shading, f.edge_erosion, f.wisps };
        rec.frag.finish = .{ f.contact_fade, f.light_bowls, f.alpha_dither, f.contact_floor_y orelse f.base_y };
        if (spatial_detail) {
            // Tilt both sampling planes through the atlas slices. Reduce the world term on the CPU so grid snaps
            // preserve the field and the fragment needs only disc-relative coordinates.
            // A moving slice through a tilted atlas can resemble a scroll in still air.
            const tilt: [2]f32 = if (coherent_wind) .{ 0, 0 } else .{ 0.03137, 0.04791 };
            const anchor_x = @as(f64, origin[0]) + detail_wind_x;
            const anchor_z = @as(f64, origin[1]) + detail_wind_z;
            const world_phase = anchor_x * tilt[0] + anchor_z * tilt[1];
            rec.frag.pixel[2..4].* = tilt;
            rec.frag.detail_phase = .{
                @floatCast(@mod(anchor_x / 8 + seed * 0.1439, 1)),
                @floatCast(@mod(anchor_z / 8 + seed * 0.3967, 1)),
                @floatCast(@mod(world_phase + t * f.morph_speed * 0.25 + seed * 0.5179, 1)),
                0,
            };
            if (f.edge_erosion > 0 or f.wisps > 0) {
                const speed = @sqrt(f.wind[0] * f.wind[0] + f.wind[1] * f.wind[1]);
                const ax: f32 = if (speed > 0) f.wind[0] / speed else 1;
                const az: f32 = if (speed > 0) f.wind[1] / speed else 0;
                const along = @as(f64, ax) * anchor_x + @as(f64, az) * anchor_z;
                const across = -@as(f64, az) * anchor_x + @as(f64, ax) * anchor_z;
                const ribbon_drift = if (coherent_wind) 0 else @as(f64, speed) * t * 0.35;
                rec.frag.ribbon = .{
                    ax,
                    az,
                    @floatCast(@mod(along / 18 - ribbon_drift, 1)),
                    @floatCast(@mod(across / 4 + seed * 0.3197, 1)),
                };
                rec.frag.detail_phase[3] = @floatCast(@mod(along * tilt[0] + across * tilt[1] + t * f.morph_speed * 0.16 + seed * 0.6299, 1));
            }
        }
        if (f.field) |fl| {
            const rw = fl.rect[2] - fl.rect[0];
            const rh = fl.rect[3] - fl.rect[1];
            const finite = std.math.isFinite(rw) and std.math.isFinite(rh) and std.math.isFinite(fl.rect[0]) and std.math.isFinite(fl.rect[1]);
            if (finite and rw > 0 and rh > 0 and fl.texture.layers == 0) {
                rec.field = fl.texture;
                rec.frag.field = .{ fl.rect[0], fl.rect[1], 1 / rw, 1 / rh };
                rec.frag.screen[3] = 0;
            }
        }
        if (rec.field == null) {
            for (&rec.frag.carver, f.carvers[0..]) |*dst, c| dst.* = .{ c.x, c.z, c.radius, c.strength };
        }
        const lit_gain = f.light_diffuse > 0 or f.light_glow > 0 or f.light_bowls > 0;
        var pick: LightPick = .{};
        if (lit_gain) {
            pick = selectFogLights(p.lights, f.center, f.radius, f.base_y, fogLightHeight(f), f.prioritize_first_light);
            st.lights_considered += pick.considered;
            st.lights_selected += pick.count;
            st.lights_dropped += pick.considered - pick.count;
        }
        var shaft_pick: ShaftPick = .{};
        if (p.lit and f.light_shadows > 0 and lit_gain) shaft_pick = selectShaftLights(p.lights, p.local_light_shadows, f);
        // accept can see the sun direction. The cascade count is available on the lit pass at draw.
        const may_use_shafts = p.lit and f.light_shadows > 0 and (shaft_pick.count > 0 or rec.shadows);
        rec.fx = fxActive(f, rec.field != null, pick.count);
        rec.motion = f.idle_morph > 0 or carveThinning(f, rec.field != null) or (f.detail_flow and f.flow > 0 and rec.field != null and spatial_detail);
        try out.put(rec);
        const plain: u4 = if (p.lit and rec.shadows) 1 else 0;
        g.mask |= @as(u16, 1) << plain;
        if (rec.fx or may_use_shafts) {
            var fx: FxBlock = .{};
            if (rec.field != null and f.flow > 0) {
                const phase = flowPhases(t, f.flow_period);
                fx.flow = .{ f.flow, f.flow_period, f.flow_max, phase.blend };
                fx.phase[0] = phase.a;
                fx.phase[1] = phase.b;
            }
            if (pick.count > 0 or shaft_pick.count > 0) {
                fx.phase[2] = @floatFromInt(pick.count);
                fx.phase[3] = f.glow_max;
                fx.light = .{ f.light_diffuse, f.light_glow, f.glow_height, f.glow_core };
                fx.lights = pick.lights;
            }
            try out.put(fx);
            if (rec.fx) g.mask |= @as(u16, 1) << (plain + fx_pipeline);
        }
        if (rec.motion) {
            var motion: MotionBlock = .{};
            motion.idle_flow[1] = if (f.detail_flow) 1 else 0;
            motion.detail_wind_and_carve[2] = f.carve_density_power;
            if (f.idle_morph > 0) {
                motion.idle_flow[0] = f.idle_morph;
                const field_flow = rec.field != null and f.flow > 0;
                const idle = flowPhases(t + if (field_flow) 0 else seed * 0.2981, f.flow_period);
                // A slower modulation breaks exact repeats without moving the stream function.
                const envelope: f32 = @floatCast(0.8 + 0.2 * @cos(t * 0.70710678118 + seed * 0.6527));
                motion.idle_flow[2] = idle.a * envelope;
                motion.idle_flow[3] = -idle.b * envelope;
                motion.detail_wind_and_carve[3] = idle.blend;
                // Same world-space period as sliceWarp() in the fragment shader.
                const warp_period = 8.0 * 1.618034;
                motion.detail_wind_and_carve[0] = @floatCast(@mod(detail_wind_x / warp_period, 1));
                motion.detail_wind_and_carve[1] = @floatCast(@mod(detail_wind_z / warp_period, 1));
            }
            try out.put(motion);
            g.mask |= motionMask(plain);
        }
        if (may_use_shafts) {
            var block = shaft_pick.block;
            block.params[0] = @intCast(shaft_pick.count);
            block.params[1] = f.shadow_taps;
            for (pick.indices[0..pick.count], 0..) |index, slot| {
                for (shaft_pick.indices[0..shaft_pick.count], 0..) |shadow_index, shaft_slot| {
                    if (index != shadow_index) continue;
                    block.params[2] |= @as(u32, 1) << @as(u5, @intCast(slot));
                    block.params[3] |= @as(u32, @intCast(shaft_slot)) << @as(u5, @intCast(slot * 2));
                    break;
                }
            }
            block.jitter = shaftJitter(t);
            try out.put(block);
            g.mask |= shaft_bit;
            if (rec.motion) g.mask |= bake_shaft_bit;
        }
        return .{ .depth = true };
    }

    /// A one-level texture of `format`, uploaded now with a command buffer of its own. Frame boundary only.
    fn makeTexture(device: hooks.Device, w: u32, h: u32, format: sdl.SDL_GPUTextureFormat, bytes: []const u8) !*sdl.SDL_GPUTexture {
        const texture = try device.image(w, h, 1, format, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
        errdefer sdl.SDL_ReleaseGPUTexture(device.handle, texture);
        const staging = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, @intCast(bytes.len));
        defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, staging);
        const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, staging, false) orelse return error.TransferMap;
        @memcpy(@as([*]u8, @ptrCast(raw))[0..bytes.len], bytes);
        sdl.SDL_UnmapGPUTransferBuffer(device.handle, staging);
        const cmd = try device.command();
        const copy = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_UploadToGPUTexture(copy, &.{ .transfer_buffer = staging }, &.{ .texture = texture, .w = w, .h = h, .d = 1 }, false);
        sdl.SDL_EndGPUCopyPass(copy);
        if (!device.submit(cmd)) return error.GpuSubmit;
        return texture;
    }

    /// A linear sampler without mips, clamped or repeated (the renderer's own for the same use).
    fn makeSampler(device: hooks.Device, repeat: bool) !*sdl.SDL_GPUSampler {
        const mode: sdl.SDL_GPUSamplerAddressMode = if (repeat) sdl.SDL_GPU_SAMPLERADDRESSMODE_REPEAT else sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
        return sdl.SDL_CreateGPUSampler(device.handle, &.{
            .min_filter = sdl.SDL_GPU_FILTER_LINEAR,
            .mag_filter = sdl.SDL_GPU_FILTER_LINEAR,
            .mipmap_mode = sdl.SDL_GPU_SAMPLERMIPMAPMODE_LINEAR,
            .max_lod = 0,
            .address_mode_u = mode,
            .address_mode_v = mode,
            .address_mode_w = sdl.SDL_GPU_SAMPLERADDRESSMODE_REPEAT,
        }) orelse error.SamplerCreation;
    }

    /// Uploads the index buffer of one tile. Frame boundary only.
    fn makeTileIndices(g: *GroundFogEffect, device: hooks.Device) !*sdl.SDL_GPUBuffer {
        const indices = try groundFogIndices(g.a, fog_tile_quads);
        defer g.a.free(indices);
        const bytes = std.mem.sliceAsBytes(indices);
        const buffer = sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = sdl.SDL_GPU_BUFFERUSAGE_INDEX, .size = @intCast(bytes.len) }) orelse return error.BufferCreation;
        errdefer sdl.SDL_ReleaseGPUBuffer(device.handle, buffer);
        const staging = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, @intCast(bytes.len));
        defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, staging);
        const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, staging, false) orelse return error.TransferMap;
        @memcpy(@as([*]u8, @ptrCast(raw))[0..bytes.len], bytes);
        sdl.SDL_UnmapGPUTransferBuffer(device.handle, staging);
        const cmd = try device.command();
        const copy = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = staging }, &.{ .buffer = buffer, .size = @intCast(bytes.len) }, false);
        sdl.SDL_EndGPUCopyPass(copy);
        if (!device.submit(cmd)) return error.GpuSubmit;
        return buffer;
    }

    /// Builds what the ground fog draws with, for the scenes this frame added (and `prepare`): the textures once, the pipelines of the formats
    /// the renderer has built. Frame boundary only.
    fn ensure(owner: *anyopaque, p: *const hooks.EnsureParams) gpu.hook.Error!void {
        const g: *GroundFogEffect = @ptrCast(@alignCast(owner));
        const device = p.device;
        if (g.mask == 0) return;
        if (g.device) |d| std.debug.assert(d.handle == device.handle); // one effect object per drawer
        g.device = device;
        if (g.noise == null) {
            // Everything is built into locals and committed together, so a failure leaves nothing half-made to be retried or unwrapped.
            const bytes = try g.a.alloc(u8, gfog_noise_size * gfog_noise_size);
            defer g.a.free(bytes);
            try groundFogNoise(g.a, bytes, 0x6f_67_66_6f_67_01);
            const noise = try makeTexture(device, gfog_noise_size, gfog_noise_size, sdl.SDL_GPU_TEXTUREFORMAT_R8_UNORM, bytes);
            errdefer sdl.SDL_ReleaseGPUTexture(device.handle, noise);
            const zero = try makeTexture(device, 1, 1, hooks.rgba, &.{ 0, 0, 0, 0 });
            errdefer sdl.SDL_ReleaseGPUTexture(device.handle, zero);
            const repeat = try makeSampler(device, true);
            errdefer sdl.SDL_ReleaseGPUSampler(device.handle, repeat);
            const clamped = try makeSampler(device, false);
            errdefer sdl.SDL_ReleaseGPUSampler(device.handle, clamped);
            const indices = try g.makeTileIndices(device);
            g.tile_indices = indices;
            g.noise = noise;
            g.zero = zero;
            g.samplers = .{ repeat, clamped };
        }
        if (g.preparing_detail and g.detail == null) {
            g.detail = g.makeDetail(device) catch null;
            if (g.detail == null) g.counts.detail_prepare_failures +|= 1;
        }
        if (g.preparing) g.bake_failed = false;
        if (g.bake[0] == null and !g.bake_failed and g.mask & (@as(u16, 1) << baked_pipeline) != 0) {
            g.makeBake(device);
            if (g.bake[0] == null) {
                g.bake_failed = true;
                g.counts.bake_prepare_failures +|= 1;
                host.log.scoped(.default).warn("ground fog: the MOTION fog's bake targets could not be created; it draws as the FX fog", .{});
            }
        }
        for (&g.sets, p.formats) |*set, format| g.ensureSlot(device, set, format, g.preparing) catch |err| return gpu.hook.narrow(err);
    }

    /// The MOTION fog's two bake targets. A device that cannot render to the format leaves them null, and the MOTION fog draws as the FX fog.
    fn makeBake(g: *GroundFogEffect, device: hooks.Device) void {
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        if (!sdl.SDL_GPUTextureSupportsFormat(device.handle, bake_format, sdl.SDL_GPU_TEXTURETYPE_2D, usage)) return;
        const shape = device.image(bake_size, bake_size, 1, bake_format, usage, false) catch return;
        const color = device.image(bake_size, bake_size, 1, bake_format, usage, false) catch {
            sdl.SDL_ReleaseGPUTexture(device.handle, shape);
            return;
        };
        g.bake = .{ shape, color };
    }

    fn makeDetail(g: *GroundFogEffect, device: hooks.Device) !*sdl.SDL_GPUTexture {
        const pixels = try g.a.alloc([4]u8, detail_atlas.width * detail_atlas.height);
        defer g.a.free(pixels);
        try detail_atlas.bake(g.a, pixels);
        return makeTexture(device, detail_atlas.width, detail_atlas.height, hooks.rgba, std.mem.sliceAsBytes(pixels));
    }

    fn ensureSlot(g: *GroundFogEffect, device: hooks.Device, set: *PipeSet, format: sdl.SDL_GPUTextureFormat, preparing: bool) !void {
        // An inactive HDR slot retains its pipelines. Replace them only when a valid format differs.
        if (format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) return;
        // The swapchain's format can change: the slot's pipelines are for the old one.
        if (set.format != format) {
            set.release(device);
            set.* = .{ .format = format };
        }
        var missing = false;
        for (set.pipes, 0..) |pipe, k| missing = missing or (pipe == null and (g.mask & ~set.failed_fx) & (@as(u16, 1) << @intCast(k)) != 0);
        if (!missing) return;
        hooks.Guard.pipelineCreation();
        var vertex: [4]?*sdl.SDL_GPUShader = @splat(null);
        defer for (vertex) |v| if (v) |x| sdl.SDL_ReleaseGPUShader(device.handle, x);
        const vertices = [_][2][]const u8{ shaders.ground_fog_vertex, shaders.ground_fog_fx_vertex, shaders.ground_fog_motion_vertex, shaders.ground_fog_bake_vertex };
        const fragments = [pipeline_count][2][]const u8{
            shaders.ground_fog,       shaders.ground_fog_lit,      shaders.ground_fog_fx,         shaders.ground_fog_fx_lit, shaders.ground_fog_shafts,
            shaders.ground_fog_baked, shaders.ground_fog_bake,     shaders.ground_fog_bake_lit,   shaders.ground_fog_bake_shafts,
        };
        for (fragments, 0..) |files, k| {
            const bit = @as(u16, 1) << @intCast(k);
            if (set.pipes[k] != null or (g.mask & ~set.failed_fx & bit) == 0) continue;
            const vertex_kind: usize = if (k > baked_pipeline) 3 else if (k == baked_pipeline) 2 else if (k >= fx_pipeline) 1 else 0;
            const pipeline = if (builtin.is_test and vertex_kind != 0 and g.inject_fx_failures > 0) failed: {
                g.inject_fx_failures -= 1;
                break :failed error.InjectedFxPipelineFailure;
            } else buildPipeline(device, &vertex[vertex_kind], vertices[vertex_kind], files, format, k);
            set.pipes[k] = pipeline catch |err| {
                if (vertex_kind == 0) return err;
                set.failed_fx |= bit;
                if (preparing) g.counts.fx_prepare_failures += 1;
                continue;
            };
        }
    }

    /// Pipeline `k` (an index of `PipeSet.pipes`). The bakes take the noise, the disturbance and the detail atlas (and the shadow atlas and the light buffer when
    /// lit) and draw a quad a tile into the two bake targets; the others take the noise, the disturbance, the depth and the detail atlas.
    fn buildPipeline(device: hooks.Device, vertex: *?*sdl.SDL_GPUShader, vertex_files: [2][]const u8, files: [2][]const u8, format: sdl.SDL_GPUTextureFormat, k: usize) !*sdl.SDL_GPUGraphicsPipeline {
        const bake = k >= bake_pipeline;
        const lit: u32 = @intFromBool(k == 1 or k == 3 or k == shaft_pipeline or k == bake_pipeline + 1 or k == bake_shaft_pipeline);
        if (vertex.* == null) vertex.* = try hooks.shader(device, vertex_files, sdl.SDL_GPU_SHADERSTAGE_VERTEX, if (bake) 0 else 2, 2, 0);
        const fs = try hooks.shader(device, files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, @as(u32, if (bake) 3 else 4) + lit, 1, lit);
        defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
        return if (bake) createBakePipeline(device, vertex.*.?, fs) else createPipeline(device, vertex.*.?, fs, format);
    }

    /// The bake's pipeline: quads into its two targets, no blending, no culling.
    fn createBakePipeline(device: hooks.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader) !*sdl.SDL_GPUGraphicsPipeline {
        const color = [2]sdl.SDL_GPUColorTargetDescription{ .{ .format = bake_format }, .{ .format = bake_format } };
        return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
            .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .front_face = sdl.SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE, .enable_depth_clip = true },
            .target_info = .{ .color_target_descriptions = &color, .num_color_targets = 2 },
        }) orelse error.PipelineCreation;
    }

    fn createPipeline(device: hooks.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat) !*sdl.SDL_GPUGraphicsPipeline {
        const inv = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
        const blend: sdl.SDL_GPUColorTargetBlendState = .{
            .enable_blend = true,
            .src_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA,
            .dst_color_blendfactor = inv,
            .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
            .dst_alpha_blendfactor = inv,
            .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        };
        const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format, .blend_state = blend }};
        return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
            .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_BACK, .front_face = sdl.SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE, .enable_depth_clip = true },
            .target_info = .{ .color_target_descriptions = &color, .num_color_targets = 1 },
        }) orelse error.PipelineCreation;
    }

    /// The ground fog pass of a scene: one instanced draw of the tiles of the grid in view over the target the scene just drew into, sampling the depth its pass stored.
    /// Skipped (the scene shows without fog) when anything it needs is missing.
    fn draw(owner: *anyopaque, payload: []align(16) const u8, p: *const hooks.PassParams) void {
        const g: *GroundFogEffect = @ptrCast(@alignCast(owner));
        const rec = hooks.payloadAs(Record, payload);
        const shadowed = p.lit != null and rec.shadows;
        const set = &g.sets[p.format_slot];
        if (set.format != p.format) return;
        const lit_k: usize = if (shadowed) 1 else 0;
        const motion_bytes: usize = if (rec.motion) @sizeOf(MotionBlock) else 0;
        const shaft_offset = motion_offset + motion_bytes;
        const shafts = if (payload.len >= shaft_offset + @sizeOf(ShaftBlock))
            hooks.payloadAs(ShaftBlock, @alignCast(payload[shaft_offset..]))
        else
            null;
        const has_cascades = shadowed and p.lit.?.sun_shadow[0] > 0;
        const want_shafts = if (shafts) |block| block.params[0] > 0 or has_cascades else false;
        // A MOTION fog needs its bake and the mesh fragment that shows it. One that is not there (its creation failed) falls back to the FX fog without the
        // MOTION features, and an FX pipeline that is not there to the plain fog: the picture stays, without them.
        const bake_k: usize = if (want_shafts and p.lit != null) bake_shaft_pipeline else bake_pipeline + lit_k;
        const baked: ?Baked = if (rec.motion and g.bake[0] != null) blk: {
            const mesh = set.pipes[baked_pipeline] orelse break :blk null;
            const bake = set.pipes[bake_k] orelse break :blk null;
            break :blk .{ .mesh = mesh, .bake = bake, .shafts = bake_k == bake_shaft_pipeline, .targets = .{ g.bake[0].?, g.bake[1].? } };
        } else null;
        const shaft_pipe = if (baked == null and want_shafts and p.lit != null) set.pipes[shaft_pipeline] else null;
        const fx_pipe = if (baked) |b| b.mesh else if (rec.fx) set.pipes[lit_k + fx_pipeline] else null;
        const shafts_on = shaft_pipe != null or (baked != null and baked.?.shafts);
        const pipe = shaft_pipe orelse fx_pipe orelse set.pipes[lit_k] orelse return;
        const bind_lit = if (baked != null) bake_k != bake_pipeline else shadowed or shaft_pipe != null;
        const depth = p.depth orelse return;
        const noise = g.noise orelse return;
        const zero = g.zero orelse return;
        const repeat = g.samplers[0] orelse return;
        const clamped = g.samplers[1] orelse return;
        const disturb = if (rec.field) |t| p.resolver.resolve(p.resolver.ctx, t.handle) else zero;
        var u = rec.frag;
        u.view_proj = p.view_proj;
        u.screen[0] = @floatFromInt(p.size[0]);
        u.screen[1] = @floatFromInt(p.size[1]);
        u.screen[2] = if (shadowed) 1 else 0;
        u.shading[3] = p.encoding;
        if (u.finish[2] > 0) {
            const period = detail_atlas.dither_size;
            const origin = rec.pixel_origin orelse .{ 0, 0 };
            u.pixel[0] = @as(f32, @floatFromInt(@mod(origin[0], period))) - @mod(@round(p.viewport[0]), period);
            u.pixel[1] = @as(f32, @floatFromInt(@mod(origin[1], period))) - @mod(@round(p.viewport[1]), period);
            if (rec.pixel_origin == null and u.eye[3] > 0.5) {
                const x = @as(f32, @floatFromInt(p.box[0])) + @as(f32, @floatFromInt(p.box[2])) * (0.5 + p.view_proj[12] * 0.5);
                const y = @as(f32, @floatFromInt(p.box[1])) + @as(f32, @floatFromInt(p.box[3])) * (0.5 - p.view_proj[13] * 0.5);
                if (std.math.isFinite(x) and std.math.isFinite(y)) {
                    u.pixel[0] = @mod(-@round(x), period);
                    u.pixel[1] = @mod(-@round(y), period);
                }
            }
        }
        const indices = g.tile_indices orelse return;
        u.fwd[3] = @floatFromInt(fog_tile_quads);
        var tiles: [fog_max_tiles]u32 align(16) = undefined;
        const view: TileView = .{
            .view_proj = p.view_proj,
            .origin = .{ u.grid[0], u.grid[1] },
            .size = u.grid[2],
            .res = rec.resolution,
            .disc = .{ u.disc[0], u.disc[1], u.disc[2] },
            .y = .{ u.look[1] + 0.02, tileTop(&u, rec.field != null) },
        };
        const tile_count = if (g.no_cull) allTiles(&tiles, rec.resolution) else cullTiles(&tiles, view);
        if (p.lit) |l| if (bind_lit) {
            u.lit_info = l.info;
            u.sun_shadow = l.sun_shadow;
            u.splits = l.splits;
            u.shadow_bias = l.shadow_bias;
        };
        // Warm encodes the same payload more than once. Count each accepted record on its first draw.
        const st = g.count(p.frame);
        const word = if (rec.ordinal < 64) &g.drawn else &g.drawn_overflow.items[rec.ordinal / 64 - 1];
        const bit = @as(u64, 1) << @as(u6, @truncate(rec.ordinal));
        const first = word.* & bit == 0;
        if (first) {
            word.* |= bit;
            const per_side = (rec.resolution + fog_tile_quads - 1) / fog_tile_quads;
            st.tiles_total += per_side * per_side;
            st.tiles_drawn += tile_count;
            st.quads_drawn += tile_count * fog_tile_quads * fog_tile_quads;
            if (shafts_on and baked == null) {
                st.shaft_scenes += 1;
                st.shadow_lights_selected += shafts.?.params[0];
            }
            if ((rec.motion and baked == null) or (!shafts_on and (want_shafts or (rec.fx and fx_pipe == null)))) st.fx_fallbacks += 1;
            if (fx_pipe != null or shaft_pipe != null) {
                st.fx_scenes += 1;
            }
        }
        if (tile_count == 0) return;
        var motion_uniform: UniformMotion = undefined;
        if (baked) |b| {
            const extent = bakeExtent(view, tiles[0..tile_count]);
            u.bake_rect = .{ extent.min[0], extent.min[1], extent.min[0] + @as(f32, @floatFromInt(extent.size[0])) * extent.texel, extent.min[1] + @as(f32, @floatFromInt(extent.size[1])) * extent.texel };
            u.bake_map = .{ extent.texel, 1 / (extent.texel * bake_size), @floatFromInt(extent.size[0]), @floatFromInt(extent.size[1]) };
            motion_uniform = .{
                .fx = .{ .base = u, .fx = hooks.payloadAs(FxBlock, payload[fx_offset..]).* },
                .motion = hooks.payloadAs(MotionBlock, payload[motion_offset..]).*,
            };
            const inputs: BakeInputs = .{ .noise = noise, .disturb = disturb, .detail = g.detail orelse zero, .repeat = repeat, .clamped = clamped };
            const drawn = bakeShape(p, b, &motion_uniform, shafts, extent, &tiles, tile_count, inputs, bind_lit);
            if (first) {
                if (drawn) {
                    st.bake_texels += tile_count * extent.per_tile * extent.per_tile;
                    if (b.shafts) {
                        st.shaft_scenes += 1;
                        st.shadow_lights_selected += shafts.?.params[0];
                    }
                } else st.fx_fallbacks += 1;
            }
            if (!drawn) return;
        }
        const box = p.box;
        const color_info: sdl.SDL_GPUColorTargetInfo = .{ .texture = p.target, .load_op = sdl.SDL_GPU_LOADOP_LOAD, .store_op = sdl.SDL_GPU_STOREOP_STORE };
        const pass = sdl.SDL_BeginGPURenderPass(p.cmd, &color_info, 1, null);
        defer sdl.SDL_EndGPURenderPass(pass);
        sdl.SDL_SetGPUViewport(pass, &.{ .x = @floatFromInt(box[0]), .y = @floatFromInt(box[1]), .w = @floatFromInt(box[2]), .h = @floatFromInt(box[3]), .min_depth = 0, .max_depth = 1 });
        sdl.SDL_SetGPUScissor(pass, &.{ .x = box[0], .y = box[1], .w = box[2], .h = box[3] });
        sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
        if (baked != null) {
            sdl.SDL_PushGPUVertexUniformData(p.cmd, 0, &motion_uniform, @sizeOf(UniformMotion));
            sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &motion_uniform, @sizeOf(UniformMotion));
        } else if (shaft_pipe != null) {
            const ux: UniformShafts = .{
                .base = u,
                .fx = hooks.payloadAs(FxBlock, payload[fx_offset..]).*,
                .shafts = shafts.?.*,
            };
            sdl.SDL_PushGPUVertexUniformData(p.cmd, 0, &ux, @sizeOf(UniformFx));
            sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &ux, @sizeOf(UniformShafts));
        } else if (fx_pipe != null) {
            const ux: UniformFx = .{ .base = u, .fx = hooks.payloadAs(FxBlock, payload[fx_offset..]).* };
            sdl.SDL_PushGPUVertexUniformData(p.cmd, 0, &ux, @sizeOf(UniformFx));
            sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &ux, @sizeOf(UniformFx));
        } else {
            sdl.SDL_PushGPUVertexUniformData(p.cmd, 0, &u, @sizeOf(Uniform));
            sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &u, @sizeOf(Uniform));
        }
        sdl.SDL_PushGPUVertexUniformData(p.cmd, 1, &tiles, @sizeOf(@TypeOf(tiles))); // the whole block, as Metal wants
        const vertex_bindings = [2]sdl.SDL_GPUTextureSamplerBinding{ .{ .texture = noise, .sampler = repeat }, .{ .texture = disturb, .sampler = clamped } };
        sdl.SDL_BindGPUVertexSamplers(pass, 0, &vertex_bindings, 2);
        var bindings: [5]sdl.SDL_GPUTextureSamplerBinding = .{
            .{ .texture = noise, .sampler = repeat },
            .{ .texture = disturb, .sampler = clamped },
            .{ .texture = depth, .sampler = p.nearest },
            .{ .texture = g.detail orelse zero, .sampler = clamped },
            undefined,
        };
        if (baked != null) {
            // The mesh fragment reads the bake, not the noise and the disturbance, and no shadow.
            bindings[0] = .{ .texture = baked.?.targets[0], .sampler = clamped };
            bindings[1] = .{ .texture = baked.?.targets[1], .sampler = clamped };
            sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, 4);
        } else {
            if (bind_lit) bindings[4] = .{ .texture = p.lit.?.atlas, .sampler = p.lit.?.atlas_sampler };
            sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, if (bind_lit) 5 else 4);
            if (bind_lit) sdl.SDL_BindGPUFragmentStorageBuffers(pass, 0, &p.lit.?.lights, 1);
        }
        sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = indices }, sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT);
        sdl.SDL_DrawGPUIndexedPrimitives(pass, fog_tile_quads * fog_tile_quads * 6, tile_count, 0, 0, 0);
    }
};

test "ground fog local shadow settings clamp to the supported counts" {
    const defaults: GroundFog3d = .{};
    try std.testing.expectEqual(@as(u8, 0), defaults.light_shadows);
    try std.testing.expectEqual(@as(u8, 1), defaults.shadow_taps);
    const low = (GroundFog3d{ .light_shadows = 1, .shadow_taps = 0 }).sanitized();
    try std.testing.expectEqual(@as(u8, 1), low.light_shadows);
    try std.testing.expectEqual(@as(u8, 1), low.shadow_taps);
    const high = (GroundFog3d{ .light_shadows = 255, .shadow_taps = 255 }).sanitized();
    try std.testing.expectEqual(@as(u8, 4), high.light_shadows);
    try std.testing.expectEqual(@as(u8, 4), high.shadow_taps);
}

test "shaft selection ranks granted lights in reach and preserves a nominated first light" {
    var lights: [fog_max_lights + 3]hooks.Light = @splat(.{ .position = .{ 0, 0.8, 0 }, .range = 6, .intensity = 20 });
    lights[0].intensity = 0.1;
    lights[1].intensity = 2;
    lights[2].intensity = 3;
    lights[3].intensity = 200;
    lights[3].position[0] = 40;
    const granted = [_]hooks.LocalLightShadow{
        .{ .light_index = 0, .first_slice = 3 },
        .{ .light_index = 1, .first_slice = 9 },
        .{ .light_index = 2, .first_slice = 15 },
        .{ .light_index = 3, .first_slice = 21 },
    };
    var settings: GroundFog3d = .{ .light_shadows = 2 };
    const normal = selectShaftLights(&lights, &granted, settings);
    try std.testing.expectEqual(@as(usize, 2), normal.count);
    try std.testing.expectEqualSlices(i32, &.{ 15, 9 }, normal.block.slices[0..normal.count]);
    settings.prioritize_first_light = true;
    const priority = selectShaftLights(&lights, &granted, settings);
    try std.testing.expectEqual(@as(usize, 2), priority.count);
    try std.testing.expectEqualSlices(i32, &.{ 3, 15 }, priority.block.slices[0..priority.count]);
}

test "a graphics preset limits the fog's grid and light marches, and low leaves it out" {
    const asked: GroundFog3d = .{ .resolution = 400, .light_shadows = 3, .density = 5, .fog_height = 0.8 };
    try std.testing.expectEqual(@as(?GroundFog3d, null), asked.limited(gpu.GraphicsPreset.of(.low)));
    const medium = asked.limited(gpu.GraphicsPreset.of(.medium)).?;
    try std.testing.expectEqual(@as(u16, 128), medium.resolution);
    try std.testing.expectEqual(@as(u8, 0), medium.light_shadows);
    try std.testing.expectEqual(@as(f32, 5), medium.density);
    const high = asked.limited(gpu.GraphicsPreset.of(.high)).?;
    try std.testing.expectEqual(asked.resolution, high.resolution);
    try std.testing.expectEqual(asked.light_shadows, high.light_shadows);
    const small: GroundFog3d = .{ .resolution = 64 };
    try std.testing.expectEqual(@as(u16, 64), small.limited(gpu.GraphicsPreset.of(.medium)).?.resolution);
}

// The per-frame example of docs/host.md "Graphics presets", kept here so that it compiles. The game keeps the preset, the limited fog and
// the effects array in its own state: the effect points at the fog until `Drawer.render` has returned.
test "the graphics preset example builds a scene that follows the level" {
    const Game = struct {
        preset: gpu.GraphicsPreset,
        fog_asked: GroundFog3d = .{},
        fog: GroundFog3d = .{},
        effects: [1]gpu.SceneEffect3d = undefined,
        ground_fog: GroundFogEffect,

        fn scene(game: *@This(), camera: @FieldType(gpu.Scene3d, "camera")) gpu.Scene3d {
            const preset = game.preset;
            var effects: []const gpu.SceneEffect3d = &.{};
            if (game.fog_asked.limited(preset)) |limited| {
                game.fog = limited;
                game.effects[0] = game.ground_fog.effect(&game.fog);
                effects = &game.effects;
            }
            return .{
                .camera = camera,
                .shadows = preset.shadows(.{ .cascades = 3 }),
                .ao = preset.ao(.{ .quality = .high }),
                .dof = preset.dof(.{ .focus = .{ .band = .{} }, .quality = .high }),
                .fog = preset.fog(.{ .quality = .high }),
                .soft_particles = preset.softParticles(true),
                .effects = effects,
            };
        }
    };
    const camera = @FieldType(gpu.Scene3d, "camera").perspective(1, 1, 0.1, 100, .vulkan);
    var game: Game = .{ .preset = gpu.GraphicsPreset.of(.low), .ground_fog = GroundFogEffect.init(std.testing.allocator) };
    defer game.ground_fog.deinit();
    const low = game.scene(camera);
    try std.testing.expect(low.shadows == null and low.ao == null and low.dof == null and low.effects.len == 0 and !low.soft_particles);
    try std.testing.expectEqual(gpu.FogQuality3d.low, low.fog.?.quality);
    game.preset = gpu.GraphicsPreset.of(.medium);
    const medium = game.scene(camera);
    try std.testing.expectEqual(@as(u8, 2), medium.shadows.?.cascades);
    try std.testing.expectEqual(@as(usize, 1), medium.effects.len);
    game.preset = gpu.GraphicsPreset.of(.high);
    const high = game.scene(camera);
    try std.testing.expectEqual(@as(u8, 3), high.shadows.?.cascades);
    try std.testing.expectEqual(gpu.AoQuality3d.high, high.ao.?.quality);
}
