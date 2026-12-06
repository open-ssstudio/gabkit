//! Wetness, puddles, ripples and the occlusion map (G3-5b, docs/3d.md "Wet surfaces and the occlusion map"): the settings `Scene3d.wet` takes,
//! the request an environment effect (or the wet settings) makes of the renderer's top-down occlusion map, their sanitising and the pure
//! maths of the map's window, matrix and refresh schedule. This is the renderer's built-in part of rain: the lit PBR shaders read the wet
//! settings (a uniform-branched path, nothing when `Scene3d.wet` is null) and the scene renders one top-down depth map of the
//! `Instance3d.occluder` instances with the shadow caster path. The streaks, splashes and the lightning scheduler are the `gk_env3d`
//! module's (`RainEffect`). No GPU, no SDL, no allocation.
const std = @import("std");

/// The footstep ripples one scene takes (`Wet3d.stamps`); the rest are ignored.
pub const max_stamps = 8;
/// The pools one scene takes (`Wet3d.pools`); the rest are ignored.
pub const max_pools = 4;
/// Bounds of the occlusion map's side in texels.
pub const map_min: u32 = 128;
pub const map_max: u32 = 4096;

/// When the occlusion map is drawn again. The map is persistent (a depth texture of its own, not part of the shadow atlas,
/// which is redrawn every frame), so a static roof costs nothing between refreshes.
pub const Refresh = union(enum) {
    /// Every frame.
    every_frame,
    /// Every `n` frames (and on the first frame and when `Request.refresh_now` is set).
    every: u16,
    /// Only on the first frame and when `Request.refresh_now` is set.
    on_demand,
};

/// What is asked of the occlusion map: a top-down depth map of the scene's `Instance3d.occluder` instances (roofs, awnings, walls, crates)
/// looking down over a square window of the ground. `Needs.occlusion` of an effect and `Wet3d.occlusion` both end as one of these.
pub const Request = struct {
    /// Side in texels (128 to 4096).
    resolution: u32 = 1024,
    /// The window's centre on the ground (x, z). The requester finds it (`groundCentre` is the helper the built-in request uses); the renderer
    /// snaps the window to the texel grid, and draws the map again when the centre has moved out of the window's margin.
    centre: [2]f32 = .{ 0, 0 },
    /// Half the side of the ground the map has to cover around `centre` in metres: the window's half side is this plus a margin (`mapHalf`), so a
    /// camera that moves between refreshes keeps the whole area inside the window.
    reach: f32 = 36,
    /// The world y of the ground where nothing in the map is above, and the depth range above it in metres: an occluder higher than
    /// `floor + range` is clipped out of the map. The depth is 32-bit float, so a large range costs no precision that shows.
    floor: f32 = 0,
    range: f32 = 512,
    refresh: Refresh = .{ .every = 8 },
    /// Draw the map this frame whatever `refresh` says (a roof moved, a door opened).
    refresh_now: bool = false,
};

/// The map as `Wet3d.occlusion` asks for it: the window follows the camera (`centre` null) or a point the game sets.
pub const Occlusion = struct {
    resolution: u32 = 1024,
    refresh: Refresh = .{ .every = 8 },
    refresh_now: bool = false,
    reach: f32 = 36,
    range: f32 = 512,
    /// The window's centre (x, z). Null: found from the camera (`groundCentre`).
    centre: ?[2]f32 = null,
};

pub const Puddles = struct {
    /// The share of the flat, exposed ground a full `wetness` turns to puddle (0 to 1); it rises with the wetness.
    cover: f32 = 0.55,
    /// World-space noise frequency (1 / metres): the puddles' size is about its inverse.
    scale: f32 = 0.22,
    /// Multiplies the ambient (sky) reflection in a puddle. A puddle reflects the sky and the lights only (no scene reflections), and
    /// a 35 degree view sees 5% Fresnel of them, so this is the lever that makes a puddle read as water.
    reflect: f32 = 2.5,
};

/// One expanding ring a game puts into the puddles (a footstep, a dropped item): `age` seconds since it began.
pub const Stamp = struct {
    position: [2]f32,
    age: f32 = 0,
    strength: f32 = 1,
};

/// A puddle the game places (a pond in a hollow, a spill): an irregular disc of `radius` metres around `position` (x, z) that is water
/// whenever the scene is wet, whatever the noise says.
pub const Pool = struct {
    position: [2]f32,
    radius: f32 = 1.5,
};

/// How much work the wet surfaces take. `Preset.wet` sets it from the graphics level.
pub const Quality = enum {
    /// Darker and glossier surfaces only, as `full` shades a surface in the open, with no puddles, ripples, rings or map lookup (the puddles'
    /// settings, `stamps`, `pools` and `light_size` have no effect). It is for a phone: the puddle noise and the ripples were most of the
    /// rain's cost there. Declared first: the enums of a preset run from the cheapest to the dearest.
    cheap,
    /// Wetness, puddles with their reflections, ripples, footstep rings and the rain occlusion map's shelter.
    full,
};

/// How wet the scene is, as the renderer sees it: every lit PBR surface reads it (darker, glossier, puddles, ripples). Rain is this plus the
/// `gk_env3d` module's streaks; a wet scene that is not raining is `intensity = 0`.
pub const Wet3d = struct {
    /// 0 to 1: the density of the ripples puddles show (the rain's intensity). 0 keeps the wetness and draws no rain rings (a scene that is
    /// drying out).
    intensity: f32 = 0.7,
    /// The game's clock in seconds: ripples are a function of it (a fixed step gives the same frame every run). A float holds a millisecond
    /// for about the first hour.
    time: f32 = 0,
    /// 0 to 1: how wet every lit PBR surface is (darker albedo, lower roughness, stronger specular), masked by the occlusion map and by
    /// each material's porosity (`Drawer.setMeshPorosity`). Puddles and ripples follow it.
    wetness: f32 = 1,
    /// The world y of the ground puddles form on (flat, exposed surfaces within about half a metre above it).
    floor: f32 = 0,
    puddles: Puddles = .{},
    /// The ripples' strength (0 to 2) inside puddles. They are rain rings on a hashed grid, and the `stamps` rings.
    ripples: f32 = 1,
    /// The radius of a light's glint source in metres (a lantern is about a quarter): it widens the specular lobe of a mirror-like
    /// puddle so a point light reads as a soft blob, not a sub-pixel dot.
    light_size: f32 = 0.25,
    /// Footstep ripples (at most `max_stamps`; the slice is read during `addScene` only).
    stamps: []const Stamp = &.{},
    /// Pools the game places (at most `max_pools`; the slice is read during `addScene` only). They are puddles from the first drop of
    /// wetness, and show the same reflections and ripples.
    pools: []const Pool = &.{},
    /// The occlusion map this scene asks for (wetness and puddles are masked by it: a point under a roof is dry). Null: the map an effect of
    /// the scene asks for is used, and with none the whole scene is exposed. When both ask, this one decides the map (the effect samples it, whatever its window or resolution:
    /// `Rain3d.wetFor` leaves it null so the effect's request decides).
    occlusion: ?Occlusion = null,
    /// `full` (the default) or `cheap`.
    quality: Quality = .full,
};

/// `Wet3d` with every number finite and inside its range.
pub fn sanitized(in: Wet3d) Wet3d {
    var r = in;
    r.intensity = clamp(in.intensity, 0, 1, 0.7);
    if (!std.math.isFinite(in.time)) r.time = 0;
    r.wetness = clamp(in.wetness, 0, 1, 1);
    r.floor = clamp(in.floor, -1e5, 1e5, 0);
    r.puddles.cover = clamp(in.puddles.cover, 0, 1, 0.55);
    r.puddles.scale = clamp(in.puddles.scale, 0.01, 8, 0.22);
    r.puddles.reflect = clamp(in.puddles.reflect, 0, 16, 2.5);
    r.ripples = clamp(in.ripples, 0, 2, 1);
    r.light_size = clamp(in.light_size, 0, 10, 0.25);
    if (in.occlusion) |o| {
        var c = o;
        c.resolution = std.math.clamp(o.resolution, map_min, map_max);
        c.reach = clamp(o.reach, 2, 500, 36);
        c.range = clamp(o.range, 1, 1e5, 512);
        if (o.centre) |p| c.centre = if (std.math.isFinite(p[0]) and std.math.isFinite(p[1])) p else null;
        r.occlusion = c;
    }
    return r;
}

/// `Request` with every number finite and inside its range.
pub fn sanitizedRequest(in: Request) Request {
    var r = in;
    r.resolution = std.math.clamp(in.resolution, map_min, map_max);
    r.centre = .{ clamp(in.centre[0], -1e6, 1e6, 0), clamp(in.centre[1], -1e6, 1e6, 0) };
    r.reach = clamp(in.reach, 2, 500, 36);
    r.floor = clamp(in.floor, -1e5, 1e5, 0);
    r.range = clamp(in.range, 1, 1e5, 512);
    return r;
}

fn clamp(v: f32, lo: f32, hi: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) std.math.clamp(v, lo, hi) else fallback;
}

/// Where a map or a volume of half side `reach` is centred on the ground for a camera at `eye` looking along `forward` (unit): where the
/// view axis meets the plane `y = floor` (an orthographic camera) or that point pulled in to at most `reach * 0.9` from the eye (a perspective
/// one), else ahead of the eye by half the reach. Always finite.
pub fn groundCentre(eye: [3]f32, forward: [3]f32, floor: f32, reach: f32, ortho: bool) [2]f32 {
    var out: [2]f32 = .{ eye[0], eye[2] };
    if (forward[1] < -0.05) {
        const t = (floor - eye[1]) / forward[1];
        var dx = forward[0] * t;
        var dz = forward[2] * t;
        // A perspective camera far from the ground sees its horizon: keep the centre within reach of the eye.
        const d = @sqrt(dx * dx + dz * dz);
        if (!ortho and d > reach * 0.9) {
            dx *= reach * 0.9 / d;
            dz *= reach * 0.9 / d;
        }
        out = .{ eye[0] + dx, eye[2] + dz };
    } else {
        const d = @sqrt(forward[0] * forward[0] + forward[2] * forward[2]);
        if (d > 1e-4) out = .{ eye[0] + forward[0] / d * reach * 0.5, eye[2] + forward[2] / d * reach * 0.5 };
    }
    return if (std.math.isFinite(out[0]) and std.math.isFinite(out[1])) out else .{ 0, 0 };
}

// ---------------------------------------------------------------------------------------------------------------------
// The occlusion map

/// Whether the map is drawn this frame: when it does not exist yet, when `force`, and otherwise by the schedule. `frame` counts
/// frames and `last` is the frame of the last refresh.
pub fn refreshDue(mode: Refresh, frame: u64, last: ?u64, have: bool, force: bool) bool {
    const at = last orelse return true;
    if (!have or force) return true;
    return switch (mode) {
        .every_frame => true,
        .every => |n| frame -% at >= @max(n, 1),
        .on_demand => false,
    };
}

/// The map's window: a square of side `2 * half` centred on `centre` snapped to the texel grid, so a map drawn again at a nearby
/// centre keeps its texels on the same world points (no shimmer at roof edges).
pub const Window = struct { x: f32, z: f32, half: f32, texel: f32 };

pub fn mapWindow(centre: [2]f32, half: f32, resolution: u32) Window {
    const texel = 2 * half / @as(f32, @floatFromInt(@max(resolution, 1)));
    return .{ .x = @round(centre[0] / texel) * texel, .z = @round(centre[1] / texel) * texel, .half = half, .texel = texel };
}

/// The depth range of the map: from `top` down `range` metres (reversed-Z, so the stored depth is 1 at `top` and 0 at `top -
/// range`, and a cleared texel reads as "nothing above the bottom").
pub fn mapHeight(depth: f32, top: f32, range: f32) f32 {
    return top - (1 - depth) * range;
}

/// The map's half side for an area of half side `reach`: it plus a margin, so a camera that moves between refreshes keeps the whole area
/// inside the window.
pub fn mapHalf(reach: f32) f32 {
    return reach * 1.125;
}

/// The column-major view-projection of the map: looking straight down, x to the right and z down the image, clip z in 0 to 1
/// reversed (1 at `floor + range`, 0 at `floor`), which is the depth convention of the shadow pipelines.
pub fn mapMatrix(w: Window, floor: f32, range: f32) [16]f32 {
    const k = 1 / w.half;
    const inv_range = 1 / @max(range, 1e-3);
    return .{
        k,        0,       0,                  0,
        0,        0,       inv_range,          0,
        0,        -k,      0,                  0,
        -k * w.x, k * w.z, -floor * inv_range, 1,
    };
}

/// Whether an area centred at `centre` whose half side is `need` has left the window `w` far enough that the map must be drawn again: the
/// centre has moved past half the window's margin (the window's half minus `need`, see `mapHalf`).
pub fn mapStale(w: Window, centre: [2]f32, need: f32) bool {
    const margin = (w.half - need) * 0.5;
    return @abs(centre[0] - w.x) > margin or @abs(centre[1] - w.z) > margin or w.half < need;
}

// ---------------------------------------------------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "sanitized keeps every number finite and in range" {
    const nan = std.math.nan(f32);
    var r: Wet3d = .{};
    r.intensity = nan;
    r.time = nan;
    r.floor = nan;
    r.occlusion = .{ .resolution = 3, .reach = nan, .range = 0, .centre = .{ nan, 0 } };
    r.wetness = nan;
    r.puddles.scale = 0;
    r.puddles.reflect = nan;
    r.ripples = 100;
    r.light_size = nan;
    const s = sanitized(r);
    try testing.expectEqual(@as(f32, 0.7), s.intensity);
    try testing.expectEqual(@as(f32, 0), s.time);
    try testing.expectEqual(@as(f32, 0), s.floor);
    try testing.expectEqual(map_min, s.occlusion.?.resolution);
    try testing.expectEqual(@as(f32, 36), s.occlusion.?.reach);
    try testing.expectEqual(@as(f32, 1), s.occlusion.?.range);
    try testing.expect(s.occlusion.?.centre == null);
    const q = sanitizedRequest(.{ .resolution = 1 << 20, .centre = .{ nan, 1e9 }, .reach = 0, .floor = nan, .range = nan });
    try testing.expectEqual(map_max, q.resolution);
    try testing.expectEqual(@as(f32, 0), q.centre[0]);
    try testing.expectEqual(@as(f32, 1e6), q.centre[1]);
    try testing.expectEqual(@as(f32, 2), q.reach);
    try testing.expectEqual(@as(f32, 0), q.floor);
    try testing.expectEqual(@as(f32, 512), q.range);
    try testing.expectEqual(@as(f32, 1), s.wetness);
    try testing.expectEqual(@as(f32, 0.01), s.puddles.scale);
    try testing.expectEqual(@as(f32, 2.5), s.puddles.reflect);
    try testing.expectEqual(@as(f32, 2), s.ripples);
    try testing.expectEqual(@as(f32, 0.25), s.light_size);
    // The defaults are already in range.
    const d = sanitized(.{});
    try testing.expectEqual((Wet3d{}).intensity, d.intensity);
    try testing.expect(d.occlusion == null);
}

test "occlusion refresh schedule" {
    try testing.expect(refreshDue(.on_demand, 5, null, false, false));
    try testing.expect(refreshDue(.on_demand, 5, 5, false, false));
    try testing.expect(!refreshDue(.on_demand, 500, 5, true, false));
    try testing.expect(refreshDue(.on_demand, 500, 5, true, true));
    try testing.expect(refreshDue(.every_frame, 6, 5, true, false));
    const every: Refresh = .{ .every = 4 };
    try testing.expect(!refreshDue(every, 6, 5, true, false));
    try testing.expect(!refreshDue(every, 8, 5, true, false));
    try testing.expect(refreshDue(every, 9, 5, true, false));
    try testing.expect(refreshDue(.{ .every = 0 }, 6, 5, true, false));
    var n: u32 = 0;
    var last: ?u64 = null;
    for (0..100) |f| {
        if (refreshDue(every, f, last, last != null, false)) {
            n += 1;
            last = f;
        }
    }
    try testing.expectEqual(@as(u32, 25), n);
}

test "map window snaps to the texel grid and the height decodes" {
    const w = mapWindow(.{ 10.013, -3.2 }, 32, 1024);
    try testing.expectApproxEqAbs(@as(f32, 64.0 / 1024.0), w.texel, 1e-7);
    try testing.expectApproxEqAbs(@round(w.x / w.texel) * w.texel, w.x, 1e-4);
    const w2 = mapWindow(.{ 10.013 + w.texel * 0.1, -3.2 }, 32, 1024);
    try testing.expectEqual(w.x, w2.x);
    try testing.expectApproxEqAbs(@as(f32, 12), mapHeight(1, 12, 16), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -4), mapHeight(0, 12, 16), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 4), mapHeight(0.5, 12, 16), 1e-6);
}

test "map matrix puts the window's corners at clip's corners and the top at depth 1" {
    const w = mapWindow(.{ 10, -4 }, 20, 1024);
    const m = mapMatrix(w, 2, 28);
    const apply = struct {
        fn at(mm: [16]f32, x: f32, y: f32, z: f32) [3]f32 {
            return .{ mm[0] * x + mm[4] * y + mm[8] * z + mm[12], mm[1] * x + mm[5] * y + mm[9] * z + mm[13], mm[2] * x + mm[6] * y + mm[10] * z + mm[14] };
        }
    }.at;
    const lo = apply(m, w.x - 20, 2, w.z - 20);
    try testing.expectApproxEqAbs(@as(f32, -1), lo[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), lo[1], 1e-5); // the image's top row is the window's small z
    try testing.expectApproxEqAbs(@as(f32, 0), lo[2], 1e-5);
    const hi = apply(m, w.x + 20, 30, w.z + 20);
    try testing.expectApproxEqAbs(@as(f32, 1), hi[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -1), hi[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), hi[2], 1e-5);
    // The stored depth decodes back to the world height.
    try testing.expectApproxEqAbs(@as(f32, 9), mapHeight(0.25, 30, 28), 1e-5);
}

test "map stale when the volume leaves the margin, and the half covers the volume" {
    const half = mapHalf(20);
    try testing.expect(half > 20);
    const w = mapWindow(.{ 0, 0 }, half, 1024);
    try testing.expect(!mapStale(w, .{ 0, 0 }, 20));
    try testing.expect(!mapStale(w, .{ 1, -1 }, 20));
    try testing.expect(mapStale(w, .{ 2, 0 }, 20));
}

test "groundCentre: where the axis meets the floor, pulled in for a perspective camera, finite always" {
    // Looking straight down from 10 m: the point below.
    const down = groundCentre(.{ 3, 10, 4 }, .{ 0, -1, 0 }, 0, 36, false);
    try testing.expectApproxEqAbs(@as(f32, 3), down[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 4), down[1], 1e-5);
    // A 45 degree view from 100 m meets the floor 100 m out: an orthographic camera takes it, a perspective one is pulled in to 0.9 reach.
    const s2: f32 = @sqrt(0.5);
    const o = groundCentre(.{ 0, 100, 0 }, .{ s2, -s2, 0 }, 0, 36, true);
    try testing.expectApproxEqAbs(@as(f32, 100), o[0], 1e-3);
    const p = groundCentre(.{ 0, 100, 0 }, .{ s2, -s2, 0 }, 0, 36, false);
    try testing.expectApproxEqAbs(@as(f32, 32.4), p[0], 1e-3);
    // A level view looks half a reach ahead; a NaN falls back to the origin.
    const level = groundCentre(.{ 0, 2, 0 }, .{ 0, 0, 1 }, 0, 36, false);
    try testing.expectApproxEqAbs(@as(f32, 18), level[1], 1e-5);
    const bad = groundCentre(.{ std.math.nan(f32), 2, 0 }, .{ 0, 0, 1 }, 0, 36, false);
    try testing.expectEqual(@as(f32, 0), bad[0]);
}
