//! The scene of `crowd-demo --rain` (G3-5b, docs/3d.md "Rain (G3-5b)"): a wet street under rain with a roof the units walk under, two
//! lanterns, puddles that mirror them, ripples under the walkers and a lightning flash every few seconds. It is the effect module's
//! demo glue: it uses the public `Scene3d.wet`, the `gk_env3d` `RainEffect` in `Scene3d.effects`, `flashLevel` and `flashLighting` and nothing
//! of the drawer's internals. `crowd-demo.zig` poses the heroes and the crowd, then asks this file for the frame.
const std = @import("std");
const host = @import("gk_host");
const gk_rng = @import("gk_rng");
const env3d = @import("gk_env3d");
const gpu = host.gpu;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;

/// The roof's footprint on the ground (x0, x1, z0, z1) and its height above it (m): the dry place the check looks for.
pub const roof = struct {
    pub const x0: f32 = -22;
    pub const x1: f32 = -12;
    pub const z0: f32 = -4;
    pub const z1: f32 = 4;
    pub const y: f32 = 3.5;
};

/// The place of the lantern whose light the puddles mirror (on the roof's near edge, outside it).
pub const lantern: [3]f32 = .{ -11.2, 2.3, 2.4 };
const lantern2: [3]f32 = .{ -25.5, 2.3, -7.5 };
/// What the isometric camera looks at.
const iso_target = Vec3.init(-17, 0, 0);

const night_sky: host.ui.draw.Color = .{ .r = 5, .g = 7, .b = 14, .a = 255 };
const day_sky: host.ui.draw.Color = .{ .r = 58, .g = 66, .b = 78, .a = 255 };

/// What a check varies; the defaults are the demo's look.
pub const Look = struct {
    /// `Wet3d.wetness` and the rain's `intensity`.
    wet: f32 = 1,
    intensity: f32 = 0.85,
    /// The streaks and splashes (the `RainEffect` in `Scene3d.effects`) at all.
    drops: bool = true,
    /// `RainDrops3d.density`; null: the demo's.
    density: ?f32 = null,
    /// `Puddles.cover` (0: no puddles, the wet ground alone).
    puddles: f32 = 0.45,
    /// A fixed flash level; null: the schedule.
    flash: ?f32 = null,
    /// The footstep ripples.
    stamps: bool = true,
    /// The lantern lights and their glow spheres.
    lamps: bool = true,
    /// The splashes among the drops.
    splashes: bool = true,
    /// The occlusion map's schedule.
    refresh: gpu.OcclusionRefresh3d = .{ .every = 8 },
    /// The roof and the crates are in the rain's occlusion map (the check turns it off to see what the roof stops).
    occluders: bool = true,
    /// A camera under the roof, looking at the ground inside its footprint: every ray stays under the roof, so rain there is rain the
    /// map failed to stop.
    under_roof: bool = false,
    /// The camera moves this far along x (metres): the rain volume follows it, and the occlusion map goes stale past its margin.
    pan: f32 = 0,
    /// No rain at all (`Scene3d.wet` null, no effect): the same street, dry; the cost table's baseline.
    off: bool = false,
};

fn limitWet(preset: ?gpu.GraphicsPreset, wet: gpu.Wet3d) ?gpu.Wet3d {
    return if (preset) |p| p.wet(wet) else wet;
}

pub const Rain = struct {
    iso: bool,
    night: bool,
    wood: gpu.MeshId,
    stone: gpu.MeshId,
    glow: gpu.MeshId,
    list: [24]gpu.Instance3d = undefined,
    count: usize = 0,
    lights: [2]gpu.Light3d = undefined,
    stamps: [8]gpu.WetStamp3d = undefined,
    pools: [2]gpu.WetPool3d = undefined,
    layers: [3]gpu.Layer = undefined,
    look: Look = .{},
    /// `--preset`: the graphics preset the wet surfaces go through (`Preset.wet`; null: as the look says).
    preset: ?gpu.GraphicsPreset = null,
    /// The effect object (one per game), the frame's settings it points at and the effect list of the scene.
    fx: env3d.RainEffect = env3d.RainEffect.init(),
    settings: env3d.Rain3d = .{},
    effects: [2]gpu.SceneEffect3d = undefined,
    /// Effects of other modules that go in the scene after the rain's (the composed `--ground-fog` shot).
    extra: ?gpu.SceneEffect3d = null,
    all: [64]gpu.Instance3d = undefined,

    pub fn init(a: std.mem.Allocator, drawer: *gpu.Drawer, night: bool, iso: bool) !Rain {
        const wood = try host.shapes.cube(a, 1, .{ .base_color = .{ 0.2, 0.14, 0.1, 1 }, .metallic = 0, .roughness = 0.8 }, &.{});
        defer a.free(wood);
        const stone = try host.shapes.cube(a, 1, .{ .base_color = .{ 0.28, 0.28, 0.3, 1 }, .metallic = 0, .roughness = 0.85 }, &.{});
        defer a.free(stone);
        const glow = try host.shapes.sphere(a, 0.18, 12, 8, .{ .base_color = .{ 0.1, 0.07, 0.03, 1 }, .emissive = .{ 9, 5, 1.8 }, .metallic = 0, .roughness = 0.5 }, &.{});
        defer a.free(glow);
        var r: Rain = .{ .iso = iso, .night = night, .wood = try drawer.loadMesh(wood, null), .stone = try drawer.loadMesh(stone, null), .glow = try drawer.loadMesh(glow, null) };
        r.buildSet();
        return r;
    }

    fn boxAt(r: *Rain, mesh: gpu.MeshId, centre: Vec3, size: Vec3, occluder: bool) void {
        r.list[r.count] = .{ .mesh = mesh, .world = Mat4.fromTrs(.{ .translation = centre, .scale = size }), .occluder = occluder };
        r.count += 1;
    }

    /// The street's furniture: the roof on four posts, two crates under it and the lantern posts.
    fn buildSet(r: *Rain) void {
        const w = roof.x1 - roof.x0;
        const d = roof.z1 - roof.z0;
        r.boxAt(r.wood, Vec3.init((roof.x0 + roof.x1) / 2, roof.y + 0.15, (roof.z0 + roof.z1) / 2), Vec3.init(w + 0.8, 0.3, d + 0.8), true);
        for ([4][2]f32{ .{ roof.x0 + 0.3, roof.z0 + 0.3 }, .{ roof.x1 - 0.3, roof.z0 + 0.3 }, .{ roof.x0 + 0.3, roof.z1 - 0.3 }, .{ roof.x1 - 0.3, roof.z1 - 0.3 } }) |p| {
            r.boxAt(r.wood, Vec3.init(p[0], roof.y / 2, p[1]), Vec3.init(0.35, roof.y, 0.35), true);
        }
        r.boxAt(r.stone, Vec3.init(-19.5, 0.45, -1.8), Vec3.init(1.1, 0.9, 1.1), true);
        r.boxAt(r.stone, Vec3.init(-17.2, 0.3, -2.6), Vec3.init(0.9, 0.6, 0.9), true);
        for ([2][3]f32{ lantern, lantern2 }) |p| {
            r.boxAt(r.wood, Vec3.init(p[0], p[1] / 2 - 0.1, p[2]), Vec3.init(0.16, p[1] - 0.2, 0.16), false);
        }
    }

    /// The flash schedule: flash `k` starts about every 3.8 s with a jitter from the game's `Rng`, so any frame order gives the same
    /// flashes.
    fn flashStart(k: u32) f32 {
        var rng = gk_rng.Rng.init(0x1f1a5 +% k);
        return 2.6 + 3.8 * @as(f32, @floatFromInt(k)) + rng.float01() * 1.2;
    }

    /// The flash level (0 to 1) at `t`.
    pub fn flashAt(t: f32) f32 {
        const k0: i32 = @intFromFloat(@floor((t - 2.6) / 3.8));
        var level: f32 = 0;
        var k = @max(k0 - 1, 0);
        while (k <= k0 + 1) : (k += 1) {
            const f: env3d.Flash3d = .{ .start = flashStart(@intCast(k)), .duration = 0.55, .seed = @intCast(k + 1) };
            level = @max(level, env3d.flashLevel3d(f, t));
        }
        return level;
    }

    pub fn camera(r: *const Rain, aspect: f32) g3.Camera {
        if (r.look.under_roof) {
            var cam = g3.Camera.perspective(0.8, aspect, 0.2, 80, .metal);
            cam.lookAt(Vec3.init(-17, 1.6, 2.5), Vec3.init(-17, 0, 1.5), Vec3.unit_y);
            return cam;
        }
        if (r.iso) {
            // The horde game's view: 35 degrees down, 45 around, the eye 120 m out, the planes wrapped around the ground slice.
            var cam = g3.Camera.ortho(24, aspect, 80, 160, .metal);
            const pitch: f32 = 35.0 * std.math.pi / 180.0;
            const yaw: f32 = 45.0 * std.math.pi / 180.0;
            const eye = Vec3.init(@cos(pitch) * @sin(yaw), @sin(pitch), @cos(pitch) * @cos(yaw)).scale(120);
            const target = iso_target.add(Vec3.init(r.look.pan, 0, 0));
            cam.lookAt(target.add(eye), target, Vec3.unit_y);
            return cam;
        }
        var cam = g3.Camera.perspective(0.8, aspect, 0.5, 300, .metal);
        cam.lookAt(Vec3.init(-5 + r.look.pan, 5.5, 17), Vec3.init(-17 + r.look.pan, 1.0, -1), Vec3.unit_y);
        return cam;
    }

    /// The pool whose surface mirrors `lamp` (x, y, z) for the demo's camera.
    pub fn glintPool(r: *const Rain, lamp: [3]f32) gpu.WetPool3d {
        if (r.iso) {
            // Orthographic: the reflection sits `h / tan(pitch)` from the lamp's foot, toward the camera.
            const pitch: f32 = 35.0 * std.math.pi / 180.0;
            const yaw: f32 = 45.0 * std.math.pi / 180.0;
            const d = lamp[1] / @tan(pitch);
            return .{ .position = .{ lamp[0] + d * @sin(yaw), lamp[2] + d * @cos(yaw) }, .radius = 1.7 };
        }
        const eye = Vec3.init(-5, 5.5, 17);
        const t = eye.y / (eye.y + lamp[1]);
        return .{ .position = .{ eye.x + t * (lamp[0] - eye.x), eye.z + t * (lamp[2] - eye.z) }, .radius = 1.7 };
    }

    /// The frame at `t`: `base` is the heroes and the ground (posed by the caller), `crowd` the walking units.
    pub fn frame(r: *Rain, base: []const gpu.Instance3d, crowd: []const gpu.VatInstance3d, t: f32, aspect: f32) gpu.Frame {
        const lk = r.look;
        const flash = lk.flash orelse flashAt(t);
        // The instances: the caller's, then the street's.
        var n: usize = 0;
        const all = &r.all;
        for (base) |inst| {
            all[n] = inst;
            n += 1;
        }
        for (r.list[0..r.count]) |inst| {
            all[n] = inst;
            all[n].occluder = inst.occluder and lk.occluders;
            n += 1;
        }
        if (lk.lamps) {
            for ([2][3]f32{ lantern, lantern2 }) |p| {
                all[n] = .{ .mesh = r.glow, .world = Mat4.translation(Vec3.init(p[0], p[1] + 0.1, p[2])) };
                n += 1;
            }
        }
        const flicker = 1 + 0.08 * @sin(t * 9);
        r.lights = .{
            .{ .position = lantern, .range = 15, .color = .{ 1, 0.68, 0.32 }, .intensity = if (lk.lamps) 46 * flicker else 0 },
            .{ .position = lantern2, .range = 13, .color = .{ 1, 0.7, 0.36 }, .intensity = if (lk.lamps) 34 * (2 - flicker) else 0 },
        };
        // Footstep ripples: a few of the walking units drop a ring every 0.45 s.
        var ns: usize = 0;
        if (lk.stamps) {
            for (crowd[0..@min(crowd.len, r.stamps.len)]) |u| {
                if (ns == r.stamps.len) break;
                const m = u.world.m;
                if (m[12] < -60 or m[12] > 20) continue;
                r.stamps[ns] = .{ .position = .{ m[12], m[14] }, .age = @mod(t + @as(f32, @floatFromInt(ns)) * 0.17, 0.9), .strength = 0.9 };
                ns += 1;
            }
        }
        // A pool where each lantern's mirror image lands from the camera: a flat mirror shows a point light at the ground point on the line
        // from the eye to the light's reflection under the floor, so the glint is a fixed spot for a fixed view.
        r.pools = .{ r.glintPool(lantern), r.glintPool(lantern2) };
        const base_light: gpu.Lighting3d = if (r.night) .{
            .sun = .{ .direction = .{ -0.5, -0.7, -0.35 }, .color = .{ 0.55, 0.65, 1 }, .intensity = 0.2 },
            .ambient = .{ .hemisphere = .{ .sky = .{ 0.035, 0.05, 0.09 }, .ground = .{ 0.012, 0.014, 0.02 } } },
        } else .{
            .sun = .{ .direction = .{ -0.5, -1, -0.35 }, .color = .{ 0.8, 0.86, 1 }, .intensity = 0.55 },
            .ambient = .{ .hemisphere = .{ .sky = .{ 0.28, 0.31, 0.37 }, .ground = .{ 0.1, 0.1, 0.1 } } },
        };
        const lighting = env3d.flashLighting3d(base_light, flash, .{});
        // The rain: its settings (the wet surfaces follow them through `wetFor`), then whatever else the demo composes.
        r.settings = .{
            .intensity = lk.intensity,
            .time = t,
            .volume = .{ .center = .{ r.look.pan, 0 }, .half_extent = .{ 34, 34 }, .height = 12 },
            .occlusion = .{ .resolution = 1024, .refresh = lk.refresh },
            .drops = .{
                .density = lk.density orelse if (r.iso) 0.1 else 0.07,
                .opacity = if (r.iso) 0.8 else 0.6,
                .glow = if (r.night) 0.2 else 0.1,
                .splashes = lk.splashes,
            },
        };
        if (!lk.drops) {
            r.settings.drops.density = 0;
            r.settings.drops.splash_density = 0;
        }
        var ne: usize = 0;
        if (!lk.off) {
            r.effects[ne] = r.fx.effect(&r.settings);
            ne += 1;
            if (r.extra) |e| {
                r.effects[ne] = e;
                ne += 1;
            }
        }
        const clear = if (r.night) night_sky else day_sky;
        r.layers = .{
            .post_world,
            .{ .scene3d = .{
                .camera = r.camera(aspect),
                .clear = .{ .color_depth = clear },
                .lighting = lighting,
                .instances = all[0..n],
                .vat_instances = crowd,
                .lights = &r.lights,

                .wet = if (lk.off) null else limitWet(r.preset, r.settings.wetFor(.{
                    .wetness = lk.wet,
                    .puddles = .{ .cover = lk.puddles, .scale = 0.4, .reflect = 1.8 },
                    .pools = if (lk.puddles > 0) &r.pools else &.{},
                    .stamps = r.stamps[0..ns],
                    .occlusion = null,
                })),
                .effects = r.effects[0..ne],
            } },
            .{ .post = if (r.night) .{ .bloom = .{ .threshold = 0.9, .intensity = 0.55 } } else .{} },
        };
        return .{ .layers = &r.layers, .clear = clear };
    }
};
