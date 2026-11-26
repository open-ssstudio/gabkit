//! The rain effect layer (G3-5b, docs/3d.md "Rain (G3-5b)"): procedural streaks and splashes, the lightning envelope and its lighting
//! helper. It is the self-contained half of rain: `wet3d.zig` (wetness, puddles, ripples, the occlusion map) is the renderer's own part
//! and this file adds the drops on top of it. Nothing here touches the drawer's internals: the settings are `Scene3d.rain_fx`, the
//! lightning helper takes and returns public `Lighting`, and the GPU draw `scene3d.zig` records for the streaks and splashes needs a
//! scene-pass hook that the effect module will own (docs/3d.md lists the hooks). No GPU, no SDL, no allocation.
//!
//! A drop is its index and the clock: streaks and splashes are two instanced draws with no vertex data and no per-drop CPU state.
const std = @import("std");
const wet = @import("wet3d.zig");
const sc3 = @import("scene3d.zig");

const Rain3d = wet.Rain3d;

/// The most streaks and splashes one scene draws, whatever the volume and the density say.
pub const max_streaks: u32 = 65536;
pub const max_splashes: u32 = 16384;
pub const splash_life: f32 = 0.4;

/// The streaks and splashes of a scene (`Scene3d.rain_fx`); where they fall, how many (with `Rain3d.intensity`), the clock and the
/// occlusion map come from `Scene3d.rain`, which a scene with `rain_fx` needs (without it nothing is drawn).
pub const Fx = struct {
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

/// `Fx` with every number finite and inside its range.
pub fn sanitized(in: Fx) Fx {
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
pub fn streakCount(fx: Fx, w: Rain3d) u32 {
    const v = w.volume;
    const volume = 4 * v.half_extent[0] * v.half_extent[1] * v.height;
    return @intFromFloat(@min(@ceil(fx.density * volume * w.intensity), @as(f32, max_streaks)));
}

pub fn splashCount(fx: Fx, w: Rain3d) u32 {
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
pub fn dropHead(index: u32, fx: Fx, w: Rain3d, centre: [2]f32) [3]f32 {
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

pub fn splashState(index: u32, fx: Fx, w: Rain3d, centre: [2]f32) ?SplashState {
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
pub fn flashLighting(base: sc3.Lighting, level: f32, look_in: FlashLook) sc3.Lighting {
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
    const pd = sc3.Vec3.init(look.direction[0], look.direction[1], look.direction[2]).normalize(sc3.Vec3.init(0, -1, 0));
    var radiance = pulse;
    var dir = pd;
    if (base.sun) |b| {
        const r: [3]f32 = .{ b.color[0] * b.intensity, b.color[1] * b.intensity, b.color[2] * b.intensity };
        const bd = sc3.Vec3.init(b.direction[0], b.direction[1], b.direction[2]).normalize(sc3.Vec3.init(0, -1, 0));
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
// Tests

const testing = std.testing;

test "sanitized keeps every number finite and in range" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    var r: Fx = .{};
    r.wind = .{ 1e9, -1e9 };
    r.fall_speed = nan;
    r.drop_length = -3;
    r.drop_width = inf;
    r.color = .{ nan, -1, 100 };
    r.opacity = 7;
    r.glow = nan;
    r.density = 1e9;
    const s = sanitized(r);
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
    var big = wet.sanitized(.{});
    big.volume.half_extent = .{ 500, 500 };
    big.volume.height = 200;
    try testing.expect(streakCount(sanitized(.{}), wet.sanitized(.{})) <= max_streaks and streakCount(s, big) == max_streaks);
}

test "counts scale with intensity and are capped" {
    var fx = sanitized(.{});
    var w = wet.sanitized(.{});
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
    const fx0 = sanitized(.{});
    var fx = fx0;
    var w = wet.sanitized(.{});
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
    const fx = sanitized(.{});
    var w = wet.sanitized(.{});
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
    const base: sc3.Lighting = .{ .sun = .{ .direction = .{ 0, -1, 0 }, .intensity = 1 }, .ambient = .{ .hemisphere = .{ .sky = .{ 0.1, 0.1, 0.1 }, .ground = .{ 0.05, 0.05, 0.05 } } } };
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
