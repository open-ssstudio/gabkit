//! Wetness, puddles, ripples and the rain occlusion map (G3-5b, docs/3d.md "Rain (G3-5b)"): the settings `Scene3d.rain` takes, their
//! sanitising and the pure maths of the map's window, matrix and refresh schedule. This is the renderer's built-in part of rain: the
//! lit PBR shaders read it (a uniform-branched path, nothing when `Scene3d.rain` is null) and the scene renders one top-down depth map
//! of the `rain_occluder` instances with the shadow caster path. The streaks, the splashes and the lightning scheduler are
//! `rain3d.zig`, an effect layer that drives the renderer through its public API only. No GPU, no SDL, no allocation.
const std = @import("std");

/// The footstep ripples one scene takes (`Rain3d.stamps`); the rest are ignored.
pub const max_stamps = 8;
/// The pools one scene takes (`Rain3d.pools`); the rest are ignored.
pub const max_pools = 4;
/// Bounds of the occlusion map's side in texels.
pub const map_min: u32 = 128;
pub const map_max: u32 = 4096;

/// When the occlusion map is drawn again. The map is persistent (a depth texture of its own, not part of the shadow atlas,
/// which is redrawn every frame), so a static roof costs nothing between refreshes.
pub const Refresh = union(enum) {
    /// Every frame.
    every_frame,
    /// Every `n` frames (and on the first frame and when `Occlusion.refresh_now` is set).
    every: u16,
    /// Only on the first frame and when `Occlusion.refresh_now` is set.
    on_demand,
};

/// The box of ground the rain covers: the occlusion map's window and the effect layer's streak volume. It is axis aligned and
/// follows the camera, but the streaks' lattice is fixed in the world, so the box moving or turning never makes the rain swim.
pub const Volume = struct {
    /// Half the box's side along x and z in metres, around its centre.
    half_extent: [2]f32 = .{ 36, 36 },
    /// The height of the box above `floor`: drops start here and fall to what they land on.
    height: f32 = 14,
    /// The world y of the ground where nothing in the occlusion map is under a drop.
    floor: f32 = 0,
    /// The box's centre on the ground (x, z). Null: found from the camera (an orthographic one: where its axis meets the floor; a
    /// perspective one: that point pulled in to the volume's reach, or ahead of the eye).
    center: ?[2]f32 = null,
};

/// The top-down depth map of the instances marked `Instance.rain_occluder` (roofs, awnings, walls, crates). Drops stop at it and
/// splash on it; wetness and puddles are masked by it (a point under a roof is dry).
pub const Occlusion = struct {
    /// Side in texels (128 to 4096); the map covers the volume's larger side plus a margin.
    resolution: u32 = 1024,
    refresh: Refresh = .{ .every = 8 },
    /// Draw the map this frame whatever `refresh` says (a roof moved, a door opened).
    refresh_now: bool = false,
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

/// The scene's rain state as the renderer sees it: how wet every lit PBR surface is and where it rains. The drops themselves are the
/// effect layer's (`rain3d.Rain`).
pub const Rain3d = struct {
    /// 0 to 1: the density of the ripples puddles show (the rain's intensity; the effect layer scales its drops with it too). 0 keeps
    /// the wetness and draws no rain rings (a scene that is drying out).
    intensity: f32 = 0.7,
    /// The game's clock in seconds: ripples (and the effect layer's drops) are a function of it (a fixed step gives the same frame every
    /// run). A float holds a millisecond for about the first hour.
    time: f32 = 0,
    volume: Volume = .{},
    occlusion: Occlusion = .{},
    /// 0 to 1: how wet every lit PBR surface is (darker albedo, lower roughness, stronger specular), masked by the occlusion map and by
    /// each material's porosity (`Drawer.setMeshPorosity`). Puddles and ripples follow it.
    wetness: f32 = 1,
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
    r.occlusion.resolution = std.math.clamp(in.occlusion.resolution, map_min, map_max);
    r.wetness = clamp(in.wetness, 0, 1, 1);
    r.puddles.cover = clamp(in.puddles.cover, 0, 1, 0.55);
    r.puddles.scale = clamp(in.puddles.scale, 0.01, 8, 0.22);
    r.puddles.reflect = clamp(in.puddles.reflect, 0, 16, 2.5);
    r.ripples = clamp(in.ripples, 0, 2, 1);
    r.light_size = clamp(in.light_size, 0, 10, 0.25);
    return r;
}

fn clamp(v: f32, lo: f32, hi: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) std.math.clamp(v, lo, hi) else fallback;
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

/// The map's depth range in metres above the floor: twice the volume's height or 512 m, so an occluder (a roof) somewhat above the
/// volume's top still shows and a tall building does not rain inside. The depth is 32-bit float, so the range costs no precision
/// that shows. Occluders higher than that are clipped out of the map.
pub fn mapRange(r: Rain3d) f32 {
    return @max(2 * r.volume.height, 512);
}

/// The map's half side for a volume: its larger half extent plus a margin, so a camera that moves between refreshes keeps the whole
/// volume inside the window.
pub fn mapHalf(r: Rain3d) f32 {
    return @max(r.volume.half_extent[0], r.volume.half_extent[1]) * 1.125;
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

/// Whether a volume centred at `centre` whose larger half extent is `need` has left the window `w` far enough that the map must be
/// drawn again: the centre has moved past half the window's margin (the window's half minus `need`, see `mapHalf`).
pub fn mapStale(w: Window, centre: [2]f32, need: f32) bool {
    const margin = (w.half - need) * 0.5;
    return @abs(centre[0] - w.x) > margin or @abs(centre[1] - w.z) > margin or w.half < need;
}

// ---------------------------------------------------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "sanitized keeps every number finite and in range" {
    const nan = std.math.nan(f32);
    var r: Rain3d = .{};
    r.intensity = nan;
    r.time = nan;
    r.volume.half_extent = .{ nan, 1e9 };
    r.volume.height = 0;
    r.volume.floor = nan;
    r.volume.center = .{ nan, 0 };
    r.occlusion.resolution = 3;
    r.wetness = nan;
    r.puddles.scale = 0;
    r.puddles.reflect = nan;
    r.ripples = 100;
    r.light_size = nan;
    const s = sanitized(r);
    try testing.expectEqual(@as(f32, 0.7), s.intensity);
    try testing.expectEqual(@as(f32, 0), s.time);
    try testing.expectEqual(@as(f32, 36), s.volume.half_extent[0]);
    try testing.expectEqual(@as(f32, 500), s.volume.half_extent[1]);
    try testing.expectEqual(@as(f32, 1), s.volume.height);
    try testing.expectEqual(@as(f32, 0), s.volume.floor);
    try testing.expect(s.volume.center == null);
    try testing.expectEqual(map_min, s.occlusion.resolution);
    try testing.expectEqual(@as(f32, 1), s.wetness);
    try testing.expectEqual(@as(f32, 0.01), s.puddles.scale);
    try testing.expectEqual(@as(f32, 2.5), s.puddles.reflect);
    try testing.expectEqual(@as(f32, 2), s.ripples);
    try testing.expectEqual(@as(f32, 0.25), s.light_size);
    // The defaults are already in range.
    const d = sanitized(.{});
    try testing.expectEqual((Rain3d{}).intensity, d.intensity);
    try testing.expectEqual((Rain3d{}).volume.half_extent, d.volume.half_extent);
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
    var r: Rain3d = .{};
    r.volume.half_extent = .{ 20, 10 };
    const half = mapHalf(r);
    try testing.expect(half > 20);
    const w = mapWindow(.{ 0, 0 }, half, 1024);
    try testing.expect(!mapStale(w, .{ 0, 0 }, 20));
    try testing.expect(!mapStale(w, .{ 1, -1 }, 20));
    try testing.expect(mapStale(w, .{ 2, 0 }, 20));
    try testing.expectEqual(@as(f32, 512), mapRange(.{ .volume = .{ .height = 14 } }));
    try testing.expectEqual(@as(f32, 600), mapRange(.{ .volume = .{ .height = 300 } }));
}
