//! Rain (G3-5b, docs/3d.md "Rain (G3-5b)") as an environment effect: procedural streaks and splashes, the lightning envelope and its lighting
//! helper. It is the effect half of rain: wetness, puddles, ripples and the occlusion map are the renderer's own (`Scene3d.wet`,
//! `Instance3d.occluder`), and this module adds the drops on top through the renderer's public hooks only. A scene lists
//! `RainEffect.effect(&settings)` in `Scene3d.effects`; the effect asks for the occlusion map (`Needs.occlusion`) and draws inside the scene's main
//! pass (`VTable.draw_in_pass`), blended over what the scene drew and depth tested against it, without sampling the depth.
//!
//! A drop is its index and the clock: streaks and splashes are two instanced draws with no vertex data and no per-drop CPU state.
const std = @import("std");
const host = @import("gk_host");
const shaders = @import("shaders.zig");
const sdl = host.sdl;
const gpu = host.gpu;
const hooks = gpu.hooks3d;
const Vec3 = host.scene3d.Vec3;

/// The box of ground the rain covers: the streaks' volume (and the occlusion map's window). It is axis aligned and follows the camera, but the
/// streaks' lattice is fixed in the world, so the box moving or turning never makes the rain swim.
pub const Volume = struct {
    /// Half the box's side along x and z in metres, around its centre.
    half_extent: [2]f32 = .{ 36, 36 },
    /// The height of the box above `floor`: drops start here and fall to what they land on.
    height: f32 = 14,
    /// The world y of the ground where nothing in the occlusion map is under a drop.
    floor: f32 = 0,
    /// The box's centre on the ground (x, z). Null: found from the camera (`groundCentre`).
    center: ?[2]f32 = null,
};

/// The occlusion map the effect asks for: drops stop at, and splash on, what `Instance3d.occluder` marks. The window is the volume's.
pub const Occlusion = struct {
    /// Side in texels (128 to 4096); the map covers the volume's larger side plus a margin.
    resolution: u32 = 1024,
    refresh: hooks.OcclusionRefresh = .{ .every = 8 },
    /// Draw the map this frame whatever `refresh` says (a roof moved, a door opened).
    refresh_now: bool = false,
};

/// A scene's rain: where it falls, how hard, the clock, and the look of the drops.
pub const Rain3d = struct {
    /// 0 to 1: the number of streaks and splashes scales with it (0 draws none). Give the scene's `Wet3d.intensity` the same value (`wetFor`).
    intensity: f32 = 0.7,
    /// The game's clock in seconds: a drop is a function of it (a fixed step gives the same frame every run). A float holds a millisecond for
    /// about the first hour. Give `Wet3d.time` the same value (`wetFor`).
    time: f32 = 0,
    volume: Volume = .{},
    /// The occlusion map the effect asks for (`Needs.occlusion`). Null: no map, drops fall to `volume.floor` through everything (a scene whose
    /// `Wet3d.occlusion` asks for the map gets it too: the effect samples that one, whatever its window).
    occlusion: ?Occlusion = .{},
    drops: Drops = .{},

    /// `base` with `intensity` and `time` of this rain and the volume's floor, so the wet surfaces follow the rain. `occlusion` is cleared:
    /// the effect's request (`Rain3d.occlusion`, sized to the volume and `prepare`d) decides the map, and the wet surfaces sample that one.
    /// (A `Wet3d.occlusion` of your own, set after this call, would decide the map instead, with its own window and resolution.)
    pub fn wetFor(r: Rain3d, base: gpu.Wet3d) gpu.Wet3d {
        var w = base;
        w.intensity = r.intensity;
        w.time = r.time;
        w.floor = r.volume.floor;
        w.occlusion = null;
        return w;
    }
};

/// `Rain3d` with every number finite and inside its range.
pub fn sanitized(in: Rain3d) Rain3d {
    var r = in;
    r.intensity = clamp(in.intensity, 0, 1, 0.7);
    if (!std.math.isFinite(in.time)) r.time = 0;
    r.volume.half_extent = .{ clamp(in.volume.half_extent[0], 2, 500, 36), clamp(in.volume.half_extent[1], 2, 500, 36) };
    r.volume.height = clamp(in.volume.height, 1, 200, 14);
    r.volume.floor = clamp(in.volume.floor, -1e5, 1e5, 0);
    if (in.volume.center) |c| r.volume.center = if (std.math.isFinite(c[0]) and std.math.isFinite(c[1])) c else null;
    if (in.occlusion) |o| {
        var c = o;
        c.resolution = std.math.clamp(o.resolution, hooks.wet3d.map_min, hooks.wet3d.map_max);
        r.occlusion = c;
    }
    r.drops = sanitizedDrops(in.drops);
    return r;
}

/// The depth range of the occlusion map in metres above the floor: twice the volume's height or 512 m, so an occluder (a roof) somewhat above
/// the volume's top still shows and a tall building does not rain inside.
pub fn mapRange(r: Rain3d) f32 {
    return @max(2 * r.volume.height, 512);
}

/// The most streaks and splashes one scene draws, whatever the volume and the density say.
pub const max_streaks: u32 = 65536;
pub const max_splashes: u32 = 16384;
pub const splash_life: f32 = 0.4;

/// The look of the streaks and splashes (`Rain3d.drops`).
pub const Drops = struct {
    /// The drops' horizontal velocity (x, z) in m/s.
    wind: [2]f32 = .{ 1.2, 0.4 },
    fall_speed: f32 = 9,
    /// A streak's length in metres (the lengths vary by a quarter either way) and width in metres. The width has a floor of
    /// about one pixel, with the opacity lowered to match, so a thin streak does not flicker at a low internal resolution.
    drop_length: f32 = 0.9,
    drop_width: f32 = 0.012,
    /// Linear tint of the water; the streak's radiance is this times the light that reaches it.
    color: [3]f32 = .{ 0.75, 0.85, 1 },
    /// The streaks' peak opacity.
    opacity: f32 = 0.35,
    /// Added to the light a streak or a splash catches (linear radiance), so rain is faintly seen in the dark.
    glow: f32 = 0.03,
    seed: u32 = 1,
    splashes: bool = true,
    /// Streaks per cubic metre of the volume at intensity 1, and splashes per square metre of ground at intensity 1.
    density: f32 = 0.08,
    splash_density: f32 = 0.12,
};

/// `Drops` with every number finite and inside its range.
pub fn sanitizedDrops(in: Drops) Drops {
    var r = in;
    r.wind = .{ clamp(in.wind[0], -40, 40, 0), clamp(in.wind[1], -40, 40, 0) };
    r.fall_speed = clamp(in.fall_speed, 0.5, 60, 9);
    r.drop_length = clamp(in.drop_length, 0.02, 8, 0.9);
    r.drop_width = clamp(in.drop_width, 0.0005, 0.5, 0.012);
    r.color = .{ clamp(in.color[0], 0, 8, 0.75), clamp(in.color[1], 0, 8, 0.85), clamp(in.color[2], 0, 8, 1) };
    r.opacity = clamp(in.opacity, 0, 1, 0.35);
    r.glow = clamp(in.glow, 0, 4, 0.03);
    r.density = clamp(in.density, 0, 4, 0.08);
    r.splash_density = clamp(in.splash_density, 0, 4, 0.12);
    return r;
}

fn clamp(v: f32, lo: f32, hi: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) std.math.clamp(v, lo, hi) else fallback;
}

/// How many streaks and splashes a scene with these (sanitised) settings draws.
pub fn streakCount(fx: Drops, w: Rain3d) u32 {
    const v = w.volume;
    const volume = 4 * v.half_extent[0] * v.half_extent[1] * v.height;
    return @intFromFloat(@min(@ceil(fx.density * volume * w.intensity), @as(f32, max_streaks)));
}

pub fn splashCount(fx: Drops, w: Rain3d) u32 {
    if (!fx.splashes) return 0;
    const v = w.volume;
    return @intFromFloat(@min(@ceil(fx.splash_density * 4 * v.half_extent[0] * v.half_extent[1] * w.intensity), @as(f32, max_splashes)));
}

// ---------------------------------------------------------------------------------------------------------------------
// The drops' hash and wrap: `rain.glsl` is the same maths.

/// A 32-bit integer hash (the "lowbias32" mix): the shaders' `hash`.
pub fn hash(x_in: u32) u32 {
    var x = x_in;
    x ^= x >> 16;
    x *%= 0x7feb352d;
    x ^= x >> 15;
    x *%= 0x846ca68b;
    x ^= x >> 16;
    return x;
}

/// A hash of an index, a seed and a channel, in [0, 1).
pub fn hash01(index: u32, seed: u32, channel: u32) f32 {
    const h = hash(index *% 0x9E3779B1 +% hash(seed *% 0x85EBCA6B +% channel *% 0xC2B2AE35));
    return @as(f32, @floatFromInt(h >> 8)) * (1.0 / 16777216.0);
}

/// `x` brought into the window of width `period` centred on `centre` by whole periods: the torus the drops live on.
pub fn wrapAround(x: f32, centre: f32, period: f32) f32 {
    return centre + @mod(x - centre + period * 0.5, period) - period * 0.5;
}

/// Where streak `index` has its head at `w.time`: the box's lattice is fixed in the world, so for a fixed time the result for a
/// given index only changes by whole periods when `centre` moves.
pub fn dropHead(index: u32, fx: Drops, w: Rain3d, centre: [2]f32) [3]f32 {
    const v = w.volume;
    const ex = 2 * v.half_extent[0];
    const ez = 2 * v.half_extent[1];
    const bx = hash01(index, fx.seed, 0) * ex;
    const by = hash01(index, fx.seed, 1) * v.height;
    const bz = hash01(index, fx.seed, 2) * ez;
    const x = bx + fx.wind[0] * w.time;
    const z = bz + fx.wind[1] * w.time;
    const y = by - fx.fall_speed * w.time;
    return .{ wrapAround(x, centre[0], ex), v.floor + @mod(y, v.height), wrapAround(z, centre[1], ez) };
}

/// Splash slot `index` at `w.time`: its cycle number, its age in [0, 1) of the splash's life (null: between splashes), and where
/// it lands (x, z). A slot lands somewhere new each cycle.
pub const SplashState = struct { cycle: u32, age: f32, at: [2]f32 };

pub fn splashState(index: u32, fx: Drops, w: Rain3d, centre: [2]f32) ?SplashState {
    const v = w.volume;
    const period = 0.55 + 0.7 * hash01(index, fx.seed, 10);
    const t = w.time / period + hash01(index, fx.seed, 11);
    const cycle_f = @floor(t);
    const age = (t - cycle_f) * period / splash_life;
    if (age >= 1) return null;
    const cycle: u32 = @intCast(@as(i64, @intFromFloat(@mod(cycle_f, 16777216.0))));
    const k = index *% 0x2545F491 +% cycle *% 0x9E3779B1;
    const ex = 2 * v.half_extent[0];
    const ez = 2 * v.half_extent[1];
    return .{
        .cycle = cycle,
        .age = age,
        .at = .{ wrapAround(hash01(k, fx.seed, 12) * ex, centre[0], ex), wrapAround(hash01(k, fx.seed, 13) * ez, centre[1], ez) },
    };
}

/// The score that ranks point lights for lighting the streaks: bright and near the centre of the volume. Higher is better.
pub fn lightScore(luma_intensity: f32, dist2: f32) f32 {
    if (!(luma_intensity > 0) or !std.math.isFinite(dist2)) return 0;
    return luma_intensity / (dist2 + 25);
}

// ---------------------------------------------------------------------------------------------------------------------
// Lightning

/// A lightning flash: two or three strokes close together, each a hard attack and a fast decay, over `duration` seconds. The game
/// decides when (with `Rng`); this decides how it flickers.
pub const Flash = struct {
    /// The clock time the flash begins.
    start: f32,
    duration: f32 = 0.55,
    seed: u32 = 1,
};

/// 0 to 1: the flash's brightness at `time`. Zero before the flash and after its duration.
pub fn flashLevel(f: Flash, time: f32) f32 {
    const t = time - f.start;
    if (!(t >= 0) or !(t < f.duration)) return 0;
    const strokes: u32 = 2 + (hash(f.seed) & 1);
    var level: f32 = 0;
    var at: f32 = 0;
    for (0..strokes) |k| {
        const kk: u32 = @intCast(k);
        // The strokes follow each other 60 to 160 ms apart; each is weaker than the last by a hashed amount.
        if (k > 0) at += 0.06 + 0.1 * hash01(kk, f.seed, 20);
        const amp = if (k == 0) 1.0 else 0.45 + 0.45 * hash01(kk, f.seed, 21);
        const tau = 0.035 + 0.045 * hash01(kk, f.seed, 22);
        const dt = t - at;
        if (dt < 0) continue;
        // A one-frame attack, then an exponential decay with a fast shimmer on it.
        const rise = @min(dt / 0.006, 1);
        const shimmer = 0.88 + 0.12 * @sin(dt * 95 + hash01(kk, f.seed, 23) * 6.28);
        level += amp * rise * @exp(-dt / tau) * shimmer;
    }
    // The whole flash fades out in its last fifth.
    const fade = @min((f.duration - t) / (0.2 * f.duration), 1);
    return std.math.clamp(level * fade, 0, 1);
}

/// What a lightning flash adds to a scene's lighting (`flashLighting`).
pub const FlashLook = struct {
    /// Linear colour of the flash (a cold white).
    color: [3]f32 = .{ 0.78, 0.86, 1.0 },
    /// Radiance added to the ambient light at full level (half of it to the ground side of a hemisphere).
    ambient: f32 = 0.9,
    /// Radiance of the directional pulse at full level, in the sun's units. It joins the sun (the direction turns toward the pulse's
    /// by its share) or is the sun when the scene has none.
    sun: f32 = 1.8,
    /// The direction the pulse travels.
    direction: [3]f32 = .{ -0.25, -1, -0.35 },
};

/// `FlashLook` with every number finite and not negative (a direction that is not finite or has no length takes the default).
pub fn sanitizedLook(in: FlashLook) FlashLook {
    const d: FlashLook = .{};
    var r = in;
    for (&r.color, d.color) |*c, def| c.* = clamp(c.*, 0, 16, def);
    r.ambient = clamp(in.ambient, 0, 64, d.ambient);
    r.sun = clamp(in.sun, 0, 64, d.sun);
    const len2 = in.direction[0] * in.direction[0] + in.direction[1] * in.direction[1] + in.direction[2] * in.direction[2];
    if (!std.math.isFinite(len2) or len2 < 1e-12) r.direction = d.direction;
    return r;
}

/// `base` with a lightning flash of brightness `level` (0 to 1, from `flashLevel`) added: a short HDR boost of the ambient light and a
/// directional pulse. It lights the rain's streaks too, which take the scene's sun and ambient. A level of 0 (or not finite) returns `base`
/// unchanged, byte for byte.
pub fn flashLighting(base: gpu.Lighting3d, level: f32, look_in: FlashLook) gpu.Lighting3d {
    if (!(level > 0) or !std.math.isFinite(level)) return base;
    const look = sanitizedLook(look_in);
    const k = @min(level, 1);
    var out = base;
    const add: [3]f32 = .{ look.color[0] * look.ambient * k, look.color[1] * look.ambient * k, look.color[2] * look.ambient * k };
    out.ambient = switch (base.ambient) {
        .flat => |c| .{ .flat = .{ c[0] + add[0], c[1] + add[1], c[2] + add[2] } },
        .hemisphere => |h| .{ .hemisphere = .{
            .sky = .{ h.sky[0] + add[0], h.sky[1] + add[1], h.sky[2] + add[2] },
            .ground = .{ h.ground[0] + add[0] * 0.5, h.ground[1] + add[1] * 0.5, h.ground[2] + add[2] * 0.5 },
        } },
    };
    const pulse: [3]f32 = .{ look.color[0] * look.sun * k, look.color[1] * look.sun * k, look.color[2] * look.sun * k };
    const pd = Vec3.init(look.direction[0], look.direction[1], look.direction[2]).normalize(Vec3.init(0, -1, 0));
    var radiance = pulse;
    var dir = pd;
    if (base.sun) |b| {
        const r: [3]f32 = .{ b.color[0] * b.intensity, b.color[1] * b.intensity, b.color[2] * b.intensity };
        const bd = Vec3.init(b.direction[0], b.direction[1], b.direction[2]).normalize(Vec3.init(0, -1, 0));
        const lb = @max(r[0], @max(r[1], r[2]));
        const lp = @max(pulse[0], @max(pulse[1], pulse[2]));
        const w = if (lb + lp > 0) lp / (lb + lp) else 0;
        dir = bd.scale(1 - w).add(pd.scale(w)).normalize(pd);
        radiance = .{ r[0] + pulse[0], r[1] + pulse[1], r[2] + pulse[2] };
    }
    const peak = @max(radiance[0], @max(radiance[1], radiance[2]));
    out.sun = .{
        .direction = .{ dir.x, dir.y, dir.z },
        .color = if (peak > 0) .{ radiance[0] / peak, radiance[1] / peak, radiance[2] / peak } else .{ 1, 1, 1 },
        .intensity = peak,
    };
    return out;
}

/// The rain streak and splash vertex uniform (rain.glsl `Rain`).
pub const Uniform = extern struct {
    view_proj: [16]f32,
    camera: [4]f32,
    view_z: [4]f32,
    box: [4]f32,
    fall: [4]f32,
    vel: [4]f32,
    shape: [4]f32,
    tint: [4]f32,
    sun_dir: [4]f32,
    sun_color: [4]f32,
    sky: [4]f32,
    ground: [4]f32,
    pl0: [4]f32,
    pl0c: [4]f32,
    pl1: [4]f32,
    pl1c: [4]f32,
    map: [4]f32,
    map2: [4]f32,
    ids: [4]u32,
};
// ---------------------------------------------------------------------------------------------------------------------
// The effect

/// The radius of a splash's ring at full size and the height of its crown (metres).
const ring_radius: f32 = 0.22;
const crown_height: f32 = 0.16;

/// A scene's rain as `accept` built it: the vertex uniform (the view-projection, the metres per pixel and the occlusion window are filled at
/// draw) and what is drawn.
const Record = struct { u: Uniform, streaks: u32, splashes: u32, proj_y: f32 };

/// The streak and splash pipelines of one renderer slot's target format, plain (0) and fogged (1).
const PipeSet = struct {
    format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
    streak: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    splash: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),

    fn release(set: *PipeSet, device: hooks.Device) void {
        for ([_]*[2]?*sdl.SDL_GPUGraphicsPipeline{ &set.streak, &set.splash }) |pair| for (pair) |*h| {
            if (h.*) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
            h.* = null;
        };
    }
};

/// Per frame: the scenes with rain that draws something (any number), their streaks and splashes, and the scenes whose occlusion map was
/// refused (another scene of the frame has it, the scene is not lit, or the map could not be created): they draw their drops through
/// everything down to the floor. The refusals are counted when the drops are drawn.
pub const Stats = struct { scenes: u32 = 0, streaks: u32 = 0, splashes: u32 = 0, occlusion_refused: u32 = 0 };

/// What `RainEffect.prepare` builds ahead of a frame with rain.
pub const Hint = struct {
    /// The occlusion map's side in texels (`Occlusion.resolution`); 0: no map.
    resolution: u32 = 1024,
    /// The scene has `fog`: build the fogged pipelines too.
    fog: bool = false,
};

/// The rain effect: owns the streak and splash pipelines. **One per drawer** (its objects belong to one GPU device: `ensure` asserts the device does
/// not change, and `stats` answers for that drawer only); it must not move once a frame holds `effect()` or after `listenFormats`. `prepare` builds everything ahead
/// of the first frame; without it the first rainy frame builds the pipelines at the frame boundary.
pub const RainEffect = struct {
    device: ?hooks.Device = null,
    prepared_drawer: ?*gpu.Drawer = null,
    listened_owner: ?*anyopaque = null,
    /// The pipelines some frame (or `prepare`) has asked for: bit 0 plain, bit 1 fogged.
    mask: u8 = 0,
    /// By the renderer's slot (`EnsureParams.formats`).
    sets: [3]PipeSet = @splat(.{}),
    counted: u64 = 0,
    counts: Stats = .{},

    pub fn init() RainEffect {
        return .{};
    }

    /// Frees the GPU objects. Wait for the drawer first (`Drawer.wait`): frames in flight may still use them.
    pub fn deinit(r: *RainEffect) void {
        std.debug.assert(r.listened_owner == null or r.listened_owner == @as(*anyopaque, r));
        r.unlistenFormats();
        if (r.device) |device| for (&r.sets) |*set| set.release(device);
        r.* = undefined;
    }

    /// The effect to list in `Scene3d.effects`. `settings` must stay valid until the `addScene` that takes it has returned.
    pub fn effect(r: *RainEffect, settings: *const Rain3d) gpu.SceneEffect3d {
        return .{ .owner = r, .settings = settings, .tag = hooks.typeTag(Rain3d), .vtable = &vtable };
    }

    /// This frame's counters (zero when no scene of the frame used the effect).
    pub fn stats(r: *const RainEffect, drawer: *const gpu.Drawer) Stats {
        if (r.device) |d| if (d.handle != drawer.device.handle) return .{};
        return if (r.counted == drawer.scene3dStats().frame) r.counts else .{};
    }

    /// Builds the pipelines for every built target format (the fogged ones with `hint.fog`) and the occlusion map at `hint.resolution`, now, so
    /// the first rainy frame creates nothing. A rainy scene draws through the lit pipelines: call `prepareLights` for them. It calls `prepare3d`
    /// first. Opt in with `listenFormats` to pre-warm formats built later. Without a listener, call `prepare` again after the swapchain
    /// format is known if the first call ran before the window's first frame. Frame boundary only (`error.Scene3dPreparedWhileComposing`);
    /// idempotent and a no-op on a headless drawer.
    pub fn prepare(r: *RainEffect, drawer: *gpu.Drawer, hint: Hint) !void {
        std.debug.assert(r.prepared_drawer == null or r.prepared_drawer == drawer);
        if (drawer.headless) {
            r.prepared_drawer = drawer;
            return;
        }
        r.mask |= if (hint.fog) 3 else 1;
        try drawer.prepareSceneEffect(r, ensure, .{ 0, 0 });
        if (hint.resolution != 0) try drawer.prepareOcclusion(hint.resolution);
        r.prepared_drawer = drawer;
    }

    /// After `prepare`, opt in to pre-warming this effect's known variants when the drawer announces a format.
    /// `ensure` stays authoritative. After `Drawer.warm` with `swapchain_format` and no frame, an offscreen render may still poll an older
    /// scene3d swapchain format. Rebuilding that slot can waste the pre-warm. The offscreen target still draws with its own format.
    /// Keep this object at a stable address and the drawer alive until `deinit` or `unlistenFormats`.
    /// Frame boundary only. Returns the drawer's registration errors. Registering twice is a no-op.
    pub fn listenFormats(r: *RainEffect) !void {
        std.debug.assert(r.prepared_drawer != null);
        if (r.listened_owner != null) return;
        const owner: *anyopaque = r;
        try r.prepared_drawer.?.addFormatListener(.{ .owner = owner, .notify = notifyFormats });
        r.listened_owner = owner;
    }

    /// Unregisters the listener and keeps the cached pipelines. Safe to call more than once.
    pub fn unlistenFormats(r: *RainEffect) void {
        const owner = r.listened_owner orelse return;
        std.debug.assert(owner == @as(*anyopaque, r));
        r.prepared_drawer.?.removeFormatListener(owner);
        r.listened_owner = null;
    }

    fn notifyFormats(owner: *anyopaque, p: *const gpu.hook.FormatChange) gpu.hook.Error!void {
        const r: *RainEffect = @ptrCast(@alignCast(owner));
        var first_error: ?gpu.hook.Error = null;
        for (p.formats, 0..) |format, i| {
            if (!p.slotBuilt(i)) continue;
            r.ensureSlot(p.device, &r.sets[i], format) catch |err| {
                if (first_error == null) first_error = err;
            };
        }
        if (first_error) |err| return err;
    }

    /// The pipelines built so far (streaks and splashes, plain and fogged, over every format slot): constant once `prepare` has run for the
    /// formats the frames use. Tests and profilers watch it for a creation after the warm-up.
    pub fn pipelineCount(r: *const RainEffect) u32 {
        var n: u32 = 0;
        for (r.sets) |set| {
            for (set.streak) |pipe| n += @intFromBool(pipe != null);
            for (set.splash) |pipe| n += @intFromBool(pipe != null);
        }
        return n;
    }

    fn count(r: *RainEffect, frame: u64) *Stats {
        if (r.counted != frame) {
            r.counted = frame;
            r.counts = .{};
        }
        return &r.counts;
    }

    const vtable: hooks.VTable = .{ .tag = hooks.typeTag(Rain3d), .accept = accept, .ensure = ensure, .draw = draw, .draw_in_pass = drawInPass };

    /// The settings sanitised and turned into the drops' vertex uniform; asks for the occlusion map and picks the two point lights that light the drops.
    fn accept(owner: *anyopaque, settings: *const anyopaque, p: *const hooks.SceneParams, out: hooks.PayloadWriter) gpu.hook.AcceptError!?hooks.Needs {
        const r: *RainEffect = @ptrCast(@alignCast(owner));
        const rain = sanitized(@as(*const Rain3d, @ptrCast(@alignCast(settings))).*);
        const drops = rain.drops;
        const streaks = streakCount(drops, rain);
        const splashes = splashCount(drops, rain);
        // The map is wanted even by a rain that draws nothing (intensity 0: the scene is drying out, and what is under a roof stays dry).
        var needs: hooks.Needs = .{};
        const v = rain.volume;
        const reach = @max(v.half_extent[0], v.half_extent[1]);
        const centre = v.center orelse hooks.wet3d.groundCentre(p.position, p.forward, v.floor, reach, p.ortho);
        if (rain.occlusion) |o| needs.occlusion = .{
            .resolution = o.resolution,
            .centre = centre,
            .reach = reach,
            .floor = v.floor,
            .range = mapRange(rain),
            .refresh = o.refresh,
            .refresh_now = o.refresh_now,
        };
        if (streaks == 0 and splashes == 0) return if (needs.occlusion != null) needs else null;
        // The two point lights that count most for the drops: bright and near the volume's centre.
        var best: [2]f32 = .{ 0, 0 };
        var pl: [2][2][4]f32 = std.mem.zeroes([2][2][4]f32);
        for (p.lights) |*l| {
            if (l.kind != .point or !validLight(l)) continue;
            const luma = (0.2126 * l.color[0] + 0.7152 * l.color[1] + 0.0722 * l.color[2]) * l.intensity;
            const dx = l.position[0] - centre[0];
            const dy = l.position[1] - v.floor;
            const dz = l.position[2] - centre[1];
            const score = lightScore(luma, dx * dx + dy * dy + dz * dz);
            if (score <= best[1]) continue;
            const entry: [2][4]f32 = .{
                .{ l.position[0], l.position[1], l.position[2], 1 / l.range },
                .{ l.color[0] * l.intensity, l.color[1] * l.intensity, l.color[2] * l.intensity, 1 },
            };
            if (score > best[0]) {
                best[1] = best[0];
                pl[1] = pl[0];
                best[0] = score;
                pl[0] = entry;
            } else {
                best[1] = score;
                pl[1] = entry;
            }
        }
        const rec: Record = .{
            .u = .{
                .view_proj = undefined,
                .camera = p.scene.camera,
                .view_z = p.view_z,
                .box = .{ centre[0], centre[1], v.half_extent[0], v.half_extent[1] },
                .fall = .{ v.floor, v.height, rain.time, splash_life },
                .vel = .{ drops.wind[0], -drops.fall_speed, drops.wind[1], drops.drop_length },
                .shape = .{ drops.drop_width, drops.opacity, 0, 0 },
                .tint = .{ drops.color[0], drops.color[1], drops.color[2], drops.glow },
                .sun_dir = p.scene.sun_dir,
                .sun_color = p.scene.sun_color,
                .sky = p.scene.sky,
                .ground = p.scene.ground,
                .pl0 = pl[0][0],
                .pl0c = pl[0][1],
                .pl1 = pl[1][0],
                .pl1c = pl[1][1],
                .map = @splat(0),
                .map2 = .{ 0, 1, ring_radius, crown_height },
                .ids = .{ drops.seed, 0, 0, 0 },
            },
            .streaks = streaks,
            .splashes = splashes,
            .proj_y = p.proj_scale[1],
        };
        try out.put(rec);
        const c = r.count(p.frame);
        c.scenes += 1;
        c.streaks += streaks;
        c.splashes += splashes;
        r.mask |= if (p.fog) 3 else 1;
        return needs;
    }

    /// The renderer's own filter for a light it takes (finite numbers, a range, a direction for a spot).
    fn validLight(l: *const hooks.Light) bool {
        const pos = Vec3.init(l.position[0], l.position[1], l.position[2]);
        const col = Vec3.init(l.color[0], l.color[1], l.color[2]);
        return pos.isFinite() and col.isFinite() and std.math.isFinite(l.range) and l.range > 0 and std.math.isFinite(l.intensity) and l.intensity >= 0;
    }

    /// Builds the streak and splash pipelines of every target format the renderer has built, for the variants some frame (or `prepare`) asked for.
    /// Frame boundary only.
    fn ensure(owner: *anyopaque, p: *const hooks.EnsureParams) gpu.hook.Error!void {
        const r: *RainEffect = @ptrCast(@alignCast(owner));
        const device = p.device;
        if (r.mask == 0) return;
        if (r.device) |d| std.debug.assert(d.handle == device.handle); // one effect object per drawer
        r.device = device;
        for (&r.sets, p.formats) |*set, format| try r.ensureSlot(device, set, format);
    }

    fn ensureSlot(r: *RainEffect, device: hooks.Device, set: *PipeSet, format: sdl.SDL_GPUTextureFormat) !void {
        // An inactive HDR slot retains its pipelines. Replace them only when a valid format differs.
        if (format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) return;
        // The swapchain's format can change: the slot's pipelines are for the old one.
        if (set.format != format) {
            set.release(device);
            set.* = .{ .format = format };
        }
        for (0..2) |fog| {
            if (r.mask & (@as(u8, 1) << @intCast(fog)) == 0) continue;
            if (set.streak[fog] != null and set.splash[fog] != null) continue;
            hooks.Guard.pipelineCreation();
            // The occlusion map is a vertex-stage sampler.
            const vs_streak = try hooks.shader(device, shaders.rain_vertex, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 1, 1, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, vs_streak);
            const vs_splash = try hooks.shader(device, shaders.splash_vertex, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 1, 1, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, vs_splash);
            // The fogged fragment shader samples the fog volume and takes FogApply behind the classic fog block.
            const fs = try hooks.shader(device, if (fog == 1) shaders.rain_fog else shaders.rain, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, @intCast(fog), 1 + @as(u32, @intCast(fog)), 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            if (set.streak[fog] == null) set.streak[fog] = try createPipeline(device, vs_streak, fs, format);
            if (set.splash[fog] == null) set.splash[fog] = try createPipeline(device, vs_splash, fs, format);
        }
    }

    /// Straight-alpha blended, depth tested against the scene's depth (reversed-Z: greater), no depth write, no culling, no vertex data.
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
            .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .front_face = sdl.SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE, .enable_depth_clip = true },
            .depth_stencil_state = .{ .compare_op = sdl.SDL_GPU_COMPAREOP_GREATER, .enable_depth_test = true, .enable_depth_write = false },
            .target_info = .{
                .color_target_descriptions = &color,
                .num_color_targets = color.len,
                .depth_stencil_format = hooks.depth_format,
                .has_depth_stencil_target = true,
            },
        }) orelse error.PipelineCreation;
    }

    /// The drops are drawn inside the scene's main pass (`drawInPass`); nothing is left for the passes after it.
    fn draw(owner: *anyopaque, payload: []align(16) const u8, p: *const hooks.PassParams) void {
        _ = .{ owner, payload, p };
    }

    /// The streaks and the splashes: two instanced draws with no vertex data, blended over the scene, depth tested, in the scene's own pass.
    fn drawInPass(owner: *anyopaque, payload: []align(16) const u8, p: *const hooks.PassParams, pass: *sdl.SDL_GPURenderPass) void {
        const r: *RainEffect = @ptrCast(@alignCast(owner));
        // An effect that only wanted the occlusion map (no drops this frame) wrote no record.
        if (payload.len < @sizeOf(Record)) return;
        const rec = hooks.payloadAs(Record, payload);
        if (rec.streaks == 0 and rec.splashes == 0) return;
        const set = &r.sets[p.format_slot];
        if (set.format != p.format) return;
        const fi: usize = @intFromBool(p.fog != null);
        const streak = if (rec.streaks != 0) set.streak[fi] else null;
        const splash = if (rec.splashes != 0) set.splash[fi] else null;
        if (streak == null and splash == null) return;
        var u = rec.u;
        u.view_proj = p.view_proj;
        // Metres per pixel (per metre of depth for a perspective camera): the projection's scale over the viewport's height.
        const k = 2 / @max(@abs(rec.proj_y) * p.viewport[3], 1e-6);
        u.shape[2] = k;
        u.shape[3] = k;
        var map_texture = p.solid;
        if (p.occlusion) |o| {
            map_texture = o.texture;
            if (o.valid) {
                u.map = .{ o.window.x, o.window.z, 1 / (2 * o.window.half), 1 };
                u.map2[0] = o.top;
                u.map2[1] = o.range;
            } else r.count(p.frame).occlusion_refused += 1;
        }
        const map_binding: sdl.SDL_GPUTextureSamplerBinding = .{ .texture = map_texture, .sampler = p.nearest };
        const pipes = [2]struct { pipe: ?*sdl.SDL_GPUGraphicsPipeline, verts: u32, count: u32 }{
            .{ .pipe = streak, .verts = 6, .count = rec.streaks },
            .{ .pipe = splash, .verts = 24, .count = rec.splashes },
        };
        for (pipes) |d| {
            const pipe = d.pipe orelse continue;
            sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
            sdl.SDL_PushGPUVertexUniformData(p.cmd, 0, &u, @sizeOf(Uniform));
            sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &p.cfog, @sizeOf(hooks.ClassicFog));
            sdl.SDL_BindGPUVertexSamplers(pass, 0, &map_binding, 1);
            if (p.fog) |f| {
                sdl.SDL_PushGPUFragmentUniformData(p.cmd, 1, &f.apply, @sizeOf(hooks.FogApply));
                sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = f.volume, .sampler = f.sampler }, 1);
            }
            sdl.SDL_DrawGPUPrimitives(pass, d.verts, d.count, 0, 0);
        }
    }
};

// ---------------------------------------------------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "sanitized keeps every number finite and in range" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    var r: Drops = .{};
    r.wind = .{ 1e9, -1e9 };
    r.fall_speed = nan;
    r.drop_length = -3;
    r.drop_width = inf;
    r.color = .{ nan, -1, 100 };
    r.opacity = 7;
    r.glow = nan;
    r.density = 1e9;
    const s = sanitizedDrops(r);
    try testing.expectEqual(@as(f32, 40), s.wind[0]);
    try testing.expectEqual(@as(f32, -40), s.wind[1]);
    try testing.expectEqual(@as(f32, 9), s.fall_speed);
    try testing.expectEqual(@as(f32, 0.02), s.drop_length);
    try testing.expectEqual(@as(f32, 0.012), s.drop_width);
    try testing.expectEqual(@as(f32, 0.75), s.color[0]);
    try testing.expectEqual(@as(f32, 0), s.color[1]);
    try testing.expectEqual(@as(f32, 8), s.color[2]);
    try testing.expectEqual(@as(f32, 1), s.opacity);
    try testing.expectEqual(@as(f32, 0.03), s.glow);
    try testing.expectEqual(@as(f32, 4), s.density);
    var big = sanitized(.{});
    big.volume.half_extent = .{ 500, 500 };
    big.volume.height = 200;
    try testing.expect(streakCount(sanitizedDrops(.{}), sanitized(.{})) <= max_streaks and streakCount(s, big) == max_streaks);
}

test "counts scale with intensity and are capped" {
    var fx = sanitizedDrops(.{});
    var w = sanitized(.{});
    w.intensity = 0;
    try testing.expectEqual(@as(u32, 0), streakCount(fx, w));
    try testing.expectEqual(@as(u32, 0), splashCount(fx, w));
    w.intensity = 0.5;
    const half = streakCount(fx, w);
    w.intensity = 1;
    const full = streakCount(fx, w);
    try testing.expect(half > 0 and full >= 2 * half - 1 and full <= 2 * half + 1);
    try testing.expect(splashCount(fx, w) > 0);
    fx.splashes = false;
    try testing.expectEqual(@as(u32, 0), splashCount(fx, w));
}

test "hash01 is in [0, 1), deterministic and decorrelated by seed and channel" {
    var sum: f64 = 0;
    for (0..4096) |i| {
        const v = hash01(@intCast(i), 7, 0);
        try testing.expect(v >= 0 and v < 1);
        try testing.expectEqual(v, hash01(@intCast(i), 7, 0));
        sum += v;
    }
    try testing.expect(@abs(sum / 4096 - 0.5) < 0.03);
    try testing.expect(hash01(5, 1, 0) != hash01(5, 2, 0));
    try testing.expect(hash01(5, 1, 0) != hash01(5, 1, 1));
}

test "wrapAround lands in the window and is periodic" {
    try testing.expectApproxEqAbs(@as(f32, 3), wrapAround(3, 0, 10), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -4), wrapAround(6, 0, 10), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 4), wrapAround(-6, 0, 10), 1e-5);
    try testing.expectApproxEqAbs(wrapAround(3, 50, 20), wrapAround(23, 50, 20), 1e-4);
    var x: f32 = -300;
    while (x < 300) : (x += 7.3) {
        const w = wrapAround(x, 12, 20);
        try testing.expect(w >= 2 - 1e-4 and w <= 22 + 1e-4);
    }
}

test "drops stay inside the box, wrap in time and keep their world place when the box moves" {
    const fx0 = sanitizedDrops(.{});
    var fx = fx0;
    var w = sanitized(.{});
    w.volume.half_extent = .{ 20, 12 };
    w.volume.height = 10;
    w.volume.floor = 1;
    const c0 = [2]f32{ 3, -4 };
    for (0..512) |i| {
        const p = dropHead(@intCast(i), fx, w, c0);
        try testing.expect(p[0] >= c0[0] - 20 - 1e-3 and p[0] <= c0[0] + 20 + 1e-3);
        try testing.expect(p[2] >= c0[1] - 12 - 1e-3 and p[2] <= c0[1] + 12 + 1e-3);
        try testing.expect(p[1] >= 1 and p[1] <= 11 + 1e-3);
        // Moving the box by a fraction of its size moves the drop by whole periods only: where both windows hold it, it is in
        // the same place.
        const q = dropHead(@intCast(i), fx, w, .{ c0[0] + 4, c0[1] - 2 });
        const dx = q[0] - p[0];
        try testing.expect(@abs(dx) < 1e-3 or @abs(@abs(dx) - 40) < 1e-3);
        const dz = q[2] - p[2];
        try testing.expect(@abs(dz) < 1e-3 or @abs(@abs(dz) - 24) < 1e-3);
        try testing.expectEqual(p[1], q[1]);
    }
    // Falling: a later time puts a drop lower by fall_speed * dt (until it wraps from the floor back to the top).
    fx.wind = .{ 0, 0 };
    fx.fall_speed = 5;
    var moved: u32 = 0;
    for (0..64) |i| {
        w.time = 0;
        const a = dropHead(@intCast(i), fx, w, c0);
        w.time = 0.1;
        const b = dropHead(@intCast(i), fx, w, c0);
        if (a[1] - b[1] > 0.499 and a[1] - b[1] < 0.501) moved += 1 else try testing.expect(b[1] - a[1] > 9);
    }
    try testing.expect(moved > 48);
    // A period of the fall (height / speed) is the same picture.
    w.time = 0.37;
    const a = dropHead(9, fx, w, c0);
    w.time = 0.37 + 10.0 / 5.0;
    const b = dropHead(9, fx, w, c0);
    try testing.expectApproxEqAbs(a[1], b[1], 2e-3);
}

test "splash slots are on for a share of the time and land inside the box" {
    const fx = sanitizedDrops(.{});
    var w = sanitized(.{});
    w.volume.half_extent = .{ 10, 10 };
    var on: u32 = 0;
    var total: u32 = 0;
    var t: f32 = 0;
    while (t < 20) : (t += 0.05) {
        w.time = t;
        for (0..40) |i| {
            total += 1;
            if (splashState(@intCast(i), fx, w, .{ 0, 0 })) |s| {
                on += 1;
                try testing.expect(s.age >= 0 and s.age < 1);
                try testing.expect(@abs(s.at[0]) <= 10 + 1e-3 and @abs(s.at[1]) <= 10 + 1e-3);
            }
        }
    }
    const share = @as(f32, @floatFromInt(on)) / @as(f32, @floatFromInt(total));
    // Life 0.4 s over a period of 0.55 to 1.25 s.
    try testing.expect(share > 0.3 and share < 0.75);
    // A slot lands somewhere new in the next cycle.
    w.time = 0;
    const first = splashState(3, fx, w, .{ 0, 0 });
    var moved = false;
    var u: f32 = 0;
    while (u < 3) : (u += 0.02) {
        w.time = u;
        if (splashState(3, fx, w, .{ 0, 0 })) |s| {
            if (first) |f| {
                if (s.cycle != f.cycle and (s.at[0] != f.at[0] or s.at[1] != f.at[1])) moved = true;
            } else moved = moved or s.cycle > 0;
        }
    }
    try testing.expect(moved);
}

test "flashLevel: dark before and after, at least two peaks, bounded, deterministic" {
    const f: Flash = .{ .start = 2, .duration = 0.55, .seed = 9 };
    try testing.expectEqual(@as(f32, 0), flashLevel(f, 1.99));
    try testing.expectEqual(@as(f32, 0), flashLevel(f, 2.56));
    try testing.expectEqual(@as(f32, 0), flashLevel(f, std.math.nan(f32)));
    var peaks: u32 = 0;
    var prev: f32 = 0;
    var prev_up = false;
    var max: f32 = 0;
    var t: f32 = 2;
    while (t < 2.56) : (t += 1.0 / 240.0) {
        const l = flashLevel(f, t);
        try testing.expect(l >= 0 and l <= 1);
        try testing.expectEqual(l, flashLevel(f, t));
        const up = l > prev + 1e-4;
        if (prev_up and !up and prev > 0.1) peaks += 1;
        prev_up = up or (prev_up and l >= prev - 1e-4);
        prev = l;
        max = @max(max, l);
    }
    try testing.expect(peaks >= 2);
    try testing.expect(max > 0.7);
    // Another seed flickers differently.
    var differs = false;
    t = 2;
    while (t < 2.5) : (t += 0.01) {
        if (flashLevel(f, t) != flashLevel(.{ .start = 2, .duration = 0.55, .seed = 10 }, t)) differs = true;
    }
    try testing.expect(differs);
}

test "sanitizedLook: finite, not negative, a usable direction" {
    const nan = std.math.nan(f32);
    const look = sanitizedLook(.{ .color = .{ nan, -1, 99 }, .ambient = -3, .sun = std.math.inf(f32), .direction = .{ 0, 0, 0 } });
    try testing.expectEqual(@as(f32, 0.78), look.color[0]);
    try testing.expectEqual(@as(f32, 0), look.color[1]);
    try testing.expectEqual(@as(f32, 16), look.color[2]);
    try testing.expectEqual(@as(f32, 0), look.ambient);
    try testing.expectEqual(@as(f32, 1.8), look.sun);
    try testing.expectEqual(@as(f32, -1), look.direction[1]);
    const lit = flashLighting(.{ .sun = null }, 1, .{ .color = .{ nan, nan, nan }, .ambient = nan, .sun = nan, .direction = .{ nan, nan, nan } });
    try testing.expect(std.math.isFinite(lit.sun.?.intensity) and std.math.isFinite(lit.sun.?.direction[1]));
}

test "light score prefers bright and near, and is zero for nothing" {
    try testing.expect(lightScore(10, 4) > lightScore(10, 100));
    try testing.expect(lightScore(40, 100) > lightScore(10, 100));
    try testing.expectEqual(@as(f32, 0), lightScore(0, 1));
    try testing.expectEqual(@as(f32, 0), lightScore(std.math.nan(f32), 1));
    try testing.expectEqual(@as(f32, 0), lightScore(5, std.math.inf(f32)));
}

test "flashLighting: zero level is the base, a flash adds light and turns the sun toward the pulse" {
    const base: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 0, -1, 0 }, .intensity = 1 }, .ambient = .{ .hemisphere = .{ .sky = .{ 0.1, 0.1, 0.1 }, .ground = .{ 0.05, 0.05, 0.05 } } } };
    const same = flashLighting(base, 0, .{});
    try testing.expectEqual(base.sun.?.intensity, same.sun.?.intensity);
    try testing.expectEqual(base.ambient.hemisphere.sky, same.ambient.hemisphere.sky);
    try testing.expectEqual(base.sun.?.intensity, flashLighting(base, std.math.nan(f32), .{}).sun.?.intensity);
    const lit = flashLighting(base, 1, .{});
    try testing.expect(lit.ambient.hemisphere.sky[2] > 0.8);
    try testing.expect(lit.ambient.hemisphere.ground[2] > base.ambient.hemisphere.ground[2]);
    try testing.expect(lit.sun.?.intensity > 1.7);
    try testing.expect(lit.sun.?.direction[0] != 0);
    // No base sun: the pulse is the sun.
    const dark = flashLighting(.{ .sun = null }, 0.5, .{});
    try testing.expect(dark.sun != null and dark.sun.?.intensity > 0.5);
}
