//! Motion math (HostPolicies Motion/Math + Core/Motion ease table): easing functions, Catmull-Rom paths with
//! constant-speed lookup tables, and projectile control points. Pure; the host owns playback.
//!
//! `Motions` (docs/motion.md) is the playback core for animation started from code: tweens, punches, rings and shakes
//! over f32, vectors, colours, integers, rotations and 64-bit values, loops, sequences, playback control, polled events
//! and callbacks. Headless and allocation-free after `init`.

const std = @import("std");
const math = std.math;
const dmath = @import("gk_numeric").dmath;

pub const curves = @import("curve.zig");
pub const Curve = curves.Curve;
pub const Key = curves.Key;
pub const motions = @import("motions.zig");
pub const Motions = motions.Motions;
/// A fixed list of the motions an owner started, to cancel or complete them together.
pub const Group = @import("group.zig").Group;
/// Poses of a world sprite as a pure function of an age (`docs/motion.md` "Sprite poses").
pub const pose = @import("pose.zig");
/// Offset, scale, turn and flash of a sprite at one moment.
pub const Pose = pose.Pose;
/// Applies an easing curve to a time from 0 to 1.
pub const eased = pose.eased;
/// A damped sine: a kick that rings and settles.
pub const wobble = pose.wobble;
/// A single hump that starts and ends at 0.
pub const bump = pose.bump;
/// Arc paths between two points (`docs/motion.md` "Rewards flying to a counter").
pub const arc = @import("arc.zig");
/// A whole number counting to its final value, with no float drift.
pub const countUp = @import("count.zig").countUp;
/// Rewards that hop and fly along an arc to a counter, as a pure function of an age.
pub const reward_flight = @import("reward_flight.zig");
/// One group of icons that fly to a counter (`reward_flight.Flight`).
pub const RewardFlight = reward_flight.Flight;

// ---- easing ----------------------------------------------------------------------------------------------------

/// Values mirror DG.Tweening.Ease so a stored integer keeps its meaning.
pub const Ease = enum(u8) {
    unset = 0,
    linear = 1,
    in_sine = 2,
    out_sine = 3,
    in_out_sine = 4,
    in_quad = 5,
    out_quad = 6,
    in_out_quad = 7,
    in_cubic = 8,
    out_cubic = 9,
    in_out_cubic = 10,
    in_quart = 11,
    out_quart = 12,
    in_out_quart = 13,
    in_quint = 14,
    out_quint = 15,
    in_out_quint = 16,
    in_expo = 17,
    out_expo = 18,
    in_out_expo = 19,
    in_circ = 20,
    out_circ = 21,
    in_out_circ = 22,
    in_elastic = 23,
    out_elastic = 24,
    in_out_elastic = 25,
    in_back = 26,
    out_back = 27,
    in_out_back = 28,
    in_bounce = 29,
    out_bounce = 30,
    in_out_bounce = 31,
    /// The caller supplies its own curve; evaluated as linear here.
    custom_curve = 37,
    _,
};

pub const default_overshoot: f32 = 1.70158;

pub fn backIn(t: f32, overshoot: f32) f32 {
    return t * t * ((overshoot + 1) * t - overshoot);
}

pub fn backOut(t: f32, overshoot: f32) f32 {
    const u = t - 1;
    return u * u * ((overshoot + 1) * u + overshoot) + 1;
}

fn backInOut(t: f32, overshoot: f32) f32 {
    const s = overshoot * 1.525;
    return if (t < 0.5)
        (dmath.pow(2 * t, 2) * ((s + 1) * 2 * t - s)) / 2
    else
        (dmath.pow(2 * t - 2, 2) * ((s + 1) * (t * 2 - 2) + s) + 2) / 2;
}

fn bounceOut(t: f32) f32 {
    const n1: f32 = 7.5625;
    const d1: f32 = 2.75;
    if (t < 1 / d1) return n1 * t * t;
    if (t < 2 / d1) {
        const u = t - 1.5 / d1;
        return n1 * u * u + 0.75;
    }
    if (t < 2.5 / d1) {
        const u = t - 2.25 / d1;
        return n1 * u * u + 0.9375;
    }
    const u = t - 2.625 / d1;
    return n1 * u * u + 0.984375;
}

fn poly(comptime n: comptime_int, t: f32) f32 {
    var r: f32 = 1;
    inline for (0..n) |_| r *= t;
    return r;
}

fn inOutPoly(comptime n: comptime_int, t: f32) f32 {
    if (t < 0.5) return (1 << (n - 1)) * poly(n, t);
    return 1 - poly(n, -2 * t + 2) / 2;
}

/// `t` is not clamped: callers pass 0..1, and back/elastic overshoot by design. Eases other than the back family
/// follow the standard (easings.net) formulas, which is what LitMotion implements.
pub fn evaluate(ease: Ease, t: f32) f32 {
    const pi: f32 = math.pi;
    return switch (ease) {
        .unset, .out_quad => 1 - poly(2, 1 - t),
        .linear, .custom_curve => t,
        .in_sine => 1 - dmath.cos(t * pi / 2),
        .out_sine => dmath.sin(t * pi / 2),
        .in_out_sine => -(dmath.cos(pi * t) - 1) / 2,
        .in_quad => poly(2, t),
        .in_out_quad => inOutPoly(2, t),
        .in_cubic => poly(3, t),
        .out_cubic => 1 - poly(3, 1 - t),
        .in_out_cubic => inOutPoly(3, t),
        .in_quart => poly(4, t),
        .out_quart => 1 - poly(4, 1 - t),
        .in_out_quart => inOutPoly(4, t),
        .in_quint => poly(5, t),
        .out_quint => 1 - poly(5, 1 - t),
        .in_out_quint => inOutPoly(5, t),
        .in_expo => if (t == 0) 0 else dmath.exp2(10 * t - 10),
        .out_expo => if (t == 1) 1 else 1 - dmath.exp2(-10 * t),
        .in_out_expo => if (t == 0) 0 else if (t == 1) 1 else if (t < 0.5)
            dmath.exp2(20 * t - 10) / 2
        else
            (2 - dmath.exp2(-20 * t + 10)) / 2,
        .in_circ => 1 - @sqrt(1 - t * t),
        .out_circ => @sqrt(1 - poly(2, t - 1)),
        .in_out_circ => if (t < 0.5)
            (1 - @sqrt(1 - poly(2, 2 * t))) / 2
        else
            (@sqrt(1 - poly(2, -2 * t + 2)) + 1) / 2,
        .in_elastic => blk: {
            if (t == 0) break :blk 0;
            if (t == 1) break :blk 1;
            const c4: f32 = 2 * pi / 3;
            break :blk -dmath.exp2(10 * t - 10) * dmath.sin((t * 10 - 10.75) * c4);
        },
        .out_elastic => blk: {
            if (t == 0) break :blk 0;
            if (t == 1) break :blk 1;
            const c4: f32 = 2 * pi / 3;
            break :blk dmath.exp2(-10 * t) * dmath.sin((t * 10 - 0.75) * c4) + 1;
        },
        .in_out_elastic => blk: {
            if (t == 0) break :blk 0;
            if (t == 1) break :blk 1;
            const c5: f32 = 2 * pi / 4.5;
            const s = dmath.sin((20 * t - 11.125) * c5);
            break :blk if (t < 0.5)
                -(dmath.exp2(20 * t - 10) * s) / 2
            else
                (dmath.exp2(-20 * t + 10) * s) / 2 + 1;
        },
        .in_back => backIn(t, default_overshoot),
        .out_back => backOut(t, default_overshoot),
        .in_out_back => backInOut(t, default_overshoot),
        .in_bounce => 1 - bounceOut(1 - t),
        .out_bounce => bounceOut(t),
        .in_out_bounce => if (t < 0.5) (1 - bounceOut(1 - 2 * t)) / 2 else (1 + bounceOut(2 * t - 1)) / 2,
        _ => t,
    };
}

fn splatV(comptime n: usize, x: f32) @Vector(n, f32) {
    return @splat(x);
}

fn polyV(comptime n: comptime_int, comptime lanes: usize, t: @Vector(lanes, f32)) @Vector(lanes, f32) {
    var r: @Vector(lanes, f32) = @splat(1);
    inline for (0..n) |_| r *= t;
    return r;
}

fn bounceOutV(comptime n: usize, t: @Vector(n, f32)) @Vector(n, f32) {
    const n1: f32 = 7.5625;
    const d1: f32 = 2.75;
    const a = splatV(n, n1) * t * t;
    const ua = t - splatV(n, 1.5 / d1);
    const b = splatV(n, n1) * ua * ua + splatV(n, 0.75);
    const ub = t - splatV(n, 2.25 / d1);
    const c = splatV(n, n1) * ub * ub + splatV(n, 0.9375);
    const uc = t - splatV(n, 2.625 / d1);
    const d = splatV(n, n1) * uc * uc + splatV(n, 0.984375);
    return @select(f32, t < splatV(n, 1 / d1), a, @select(f32, t < splatV(n, 2 / d1), b, @select(f32, t < splatV(n, 2.5 / d1), c, d)));
}

/// `evaluate(ease, t)` for every lane of `t`, bit for bit: the same operations in the same order, each branch as a
/// selection between its two sides, and `dmath.sinV`, `cosV` and `exp2V` for the trigonometric and exponential eases.
/// Every lane must be in 0 to 1, the range a tween gives `evaluate`: outside it the bits of a NaN (from the square root of a negative
/// number) are not fixed.
pub fn evaluateVec(comptime ease: Ease, comptime n: usize, t: @Vector(n, f32)) @Vector(n, f32) {
    const V = @Vector(n, f32);
    const pi: f32 = math.pi;
    const zero: V = @splat(0);
    const one: V = @splat(1);
    const half: V = @splat(0.5);
    return switch (ease) {
        .unset, .out_quad => one - polyV(2, n, one - t),
        .linear, .custom_curve => t,
        .in_sine => one - dmath.cosV(n, t * splatV(n, pi) / splatV(n, 2)),
        .out_sine => dmath.sinV(n, t * splatV(n, pi) / splatV(n, 2)),
        .in_out_sine => -(dmath.cosV(n, splatV(n, pi) * t) - one) / splatV(n, 2),
        .in_quad => polyV(2, n, t),
        .in_out_quad => inOutPolyV(2, n, t),
        .in_cubic => polyV(3, n, t),
        .out_cubic => one - polyV(3, n, one - t),
        .in_out_cubic => inOutPolyV(3, n, t),
        .in_quart => polyV(4, n, t),
        .out_quart => one - polyV(4, n, one - t),
        .in_out_quart => inOutPolyV(4, n, t),
        .in_quint => polyV(5, n, t),
        .out_quint => one - polyV(5, n, one - t),
        .in_out_quint => inOutPolyV(5, n, t),
        .in_expo => @select(f32, t == zero, zero, dmath.exp2V(n, splatV(n, 10) * t - splatV(n, 10))),
        .out_expo => @select(f32, t == one, one, one - dmath.exp2V(n, splatV(n, -10) * t)),
        .in_out_expo => blk: {
            const low = t < half;
            const arg = @select(f32, low, splatV(n, 20) * t - splatV(n, 10), splatV(n, -20) * t + splatV(n, 10));
            const x = dmath.exp2V(n, arg);
            const y = @select(f32, low, x / splatV(n, 2), (splatV(n, 2) - x) / splatV(n, 2));
            break :blk @select(f32, t == zero, zero, @select(f32, t == one, one, y));
        },
        .in_circ => one - @sqrt(one - t * t),
        .out_circ => @sqrt(one - polyV(2, n, t - one)),
        .in_out_circ => @select(
            f32,
            t < half,
            (one - @sqrt(one - polyV(2, n, splatV(n, 2) * t))) / splatV(n, 2),
            (@sqrt(one - polyV(2, n, splatV(n, -2) * t + splatV(n, 2))) + one) / splatV(n, 2),
        ),
        .in_elastic => blk: {
            const c4: f32 = 2 * pi / 3;
            const y = -dmath.exp2V(n, splatV(n, 10) * t - splatV(n, 10)) * dmath.sinV(n, (t * splatV(n, 10) - splatV(n, 10.75)) * splatV(n, c4));
            break :blk @select(f32, t == zero, zero, @select(f32, t == one, one, y));
        },
        .out_elastic => blk: {
            const c4: f32 = 2 * pi / 3;
            const y = dmath.exp2V(n, splatV(n, -10) * t) * dmath.sinV(n, (t * splatV(n, 10) - splatV(n, 0.75)) * splatV(n, c4)) + one;
            break :blk @select(f32, t == zero, zero, @select(f32, t == one, one, y));
        },
        .in_out_elastic => blk: {
            const c5: f32 = 2 * pi / 4.5;
            const s = dmath.sinV(n, (splatV(n, 20) * t - splatV(n, 11.125)) * splatV(n, c5));
            const low = t < half;
            const e = dmath.exp2V(n, @select(f32, low, splatV(n, 20) * t - splatV(n, 10), splatV(n, -20) * t + splatV(n, 10)));
            const y = @select(f32, low, -(e * s) / splatV(n, 2), (e * s) / splatV(n, 2) + one);
            break :blk @select(f32, t == zero, zero, @select(f32, t == one, one, y));
        },
        .in_back => t * t * (splatV(n, default_overshoot + 1) * t - splatV(n, default_overshoot)),
        .out_back => blk: {
            const u = t - one;
            break :blk u * u * (splatV(n, default_overshoot + 1) * u + splatV(n, default_overshoot)) + one;
        },
        .in_out_back => blk: {
            const s: f32 = default_overshoot * 1.525;
            // `dmath.pow(x, 2)` is the f32 product of x with itself.
            const a = splatV(n, 2) * t;
            const b = splatV(n, 2) * t - splatV(n, 2);
            const lo = (a * a * ((splatV(n, s + 1) * splatV(n, 2)) * t - splatV(n, s))) / splatV(n, 2);
            const hi = (b * b * (splatV(n, s + 1) * (t * splatV(n, 2) - splatV(n, 2)) + splatV(n, s)) + splatV(n, 2)) / splatV(n, 2);
            break :blk @select(f32, t < half, lo, hi);
        },
        .in_bounce => one - bounceOutV(n, one - t),
        .out_bounce => bounceOutV(n, t),
        .in_out_bounce => @select(f32, t < half, (one - bounceOutV(n, one - splatV(n, 2) * t)) / splatV(n, 2), (one + bounceOutV(n, splatV(n, 2) * t - one)) / splatV(n, 2)),
        _ => t,
    };
}

fn inOutPolyV(comptime p: comptime_int, comptime n: usize, t: @Vector(n, f32)) @Vector(n, f32) {
    const lo = splatV(n, 1 << (p - 1)) * polyV(p, n, t);
    const hi = splatV(n, 1) - polyV(p, n, splatV(n, -2) * t + splatV(n, 2)) / splatV(n, 2);
    return @select(f32, t < splatV(n, 0.5), lo, hi);
}

// ---- Catmull-Rom path ------------------------------------------------------------------------------------------

pub const Vec3 = extern struct { x: f32, y: f32, z: f32 };

/// DOTween's open Catmull-Rom path with its constant-speed time/length tables.
pub const CatmullRomPath = struct {
    const subdivisions_per_point = 10;

    points: []Vec3,
    times: []f32,
    lengths: []f32,
    start_control: Vec3,
    end_control: Vec3,
    length: f32,

    pub const Error = error{ InvalidArgument, OutOfMemory };

    /// The start becomes the first point only when `waypoints[0]` is not (approximately) already there. Needs two
    /// points in total.
    pub fn init(gpa: std.mem.Allocator, start: Vec3, waypoints: []const Vec3) Error!CatmullRomPath {
        if (waypoints.len == 0) return error.InvalidArgument;
        const offset: usize = if (!approxEqual(waypoints[0], start)) 1 else 0;
        const n = waypoints.len + offset;
        if (n < 2) return error.InvalidArgument;

        const pts = try gpa.alloc(Vec3, n);
        errdefer gpa.free(pts);
        if (offset == 1) pts[0] = start;
        @memcpy(pts[offset..], waypoints);

        const subs = n * subdivisions_per_point;
        const times = try gpa.alloc(f32, subs);
        errdefer gpa.free(times);
        const lengths = try gpa.alloc(f32, subs);
        errdefer gpa.free(lengths);

        var self: CatmullRomPath = .{
            .points = pts,
            .times = times,
            .lengths = lengths,
            .start_control = pts[@min(1, n - 1)],
            .end_control = add(pts[n - 1], sub(pts[n - 1], pts[@max(n - 2, 0)])),
            .length = 0,
        };

        const increment: f32 = 1 / @as(f32, @floatFromInt(subs));
        var length: f32 = 0;
        var previous = self.pointAt(0);
        for (1..subs + 1) |i| {
            const perc = increment * @as(f32, @floatFromInt(i));
            const current = self.pointAt(perc);
            length += distance(current, previous);
            previous = current;
            times[i - 1] = perc;
            lengths[i - 1] = length;
        }
        self.length = length;
        return self;
    }

    pub fn deinit(self: *CatmullRomPath, gpa: std.mem.Allocator) void {
        gpa.free(self.points);
        gpa.free(self.times);
        gpa.free(self.lengths);
        self.* = undefined;
    }

    /// `normalized_distance`: eased tween progress, 0 = start, 1 = last waypoint; clamped.
    pub fn evaluate(self: CatmullRomPath, normalized_distance: f32) Vec3 {
        return self.pointAt(self.toConstantSpeedPerc(normalized_distance));
    }

    /// Normalised distance at which the path passes through point `index` (0 = first path point).
    pub fn normalizedDistanceAt(self: CatmullRomPath, index: usize) f32 {
        const perc = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(self.points.len - 1));
        var t0: f32 = 0;
        var l0: f32 = 0;
        for (self.times, self.lengths) |t, l| {
            if (t >= perc) return (l0 + (perc - t0) / (t - t0) * (l - l0)) / self.length;
            t0 = t;
            l0 = l;
        }
        return 1;
    }

    /// Path.ConvertToConstantPathPerc: first table entry longer than the target distance, then lerp.
    fn toConstantSpeedPerc(self: CatmullRomPath, perc_in: f32) f32 {
        var perc = perc_in;
        if (perc > 0 and perc < 1) {
            const target = self.length * perc;
            var low: usize = 0;
            var high: usize = self.lengths.len - 1;
            while (low < high) {
                const mid = (low + high) >> 1;
                if (self.lengths[mid] > target) high = mid else low = mid + 1;
            }
            const t0: f32 = if (low > 0) self.times[low - 1] else 0;
            const l0: f32 = if (low > 0) self.lengths[low - 1] else 0;
            perc = t0 + (target - l0) / (self.lengths[low] - l0) * (self.times[low] - t0);
        }
        return clamp01(perc);
    }

    /// CatmullRomDecoder.GetPoint for an open path: `perc` spans all segments uniformly. A NaN `perc` (degenerate
    /// zero-length path) selects segment 0 and yields a NaN point, like the CoreCLR cast.
    fn pointAt(self: CatmullRomPath, perc: f32) Vec3 {
        const sections = self.points.len - 1;
        const sf: f32 = @floatFromInt(sections);
        const raw = @floor(perc * sf);
        const seg_unclamped: usize = if (math.isNan(raw) or raw < 0) 0 else if (raw >= sf) sections else @intFromFloat(raw);
        const segment = @min(seg_unclamped, sections - 1);
        const u = perc * sf - @as(f32, @floatFromInt(segment));
        const a = if (segment == 0) self.start_control else self.points[segment - 1];
        const b = self.points[segment];
        const c = self.points[segment + 1];
        const d = if (segment + 2 > self.points.len - 1) self.end_control else self.points[segment + 2];
        return .{
            .x = comp(a.x, b.x, c.x, d.x, u),
            .y = comp(a.y, b.y, c.y, d.y, u),
            .z = comp(a.z, b.z, c.z, d.z, u),
        };
    }

    fn comp(a: f32, b: f32, c: f32, d: f32, u: f32) f32 {
        const t1 = (-a + 3 * b - 3 * c + d) * (u * u * u);
        const t2 = (2 * a - 5 * b + 4 * c - d) * (u * u);
        const t3 = (-a + c) * u;
        return 0.5 * (t1 + t2 + t3 + 2 * b);
    }
};

fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
}
fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
}
fn distance(a: Vec3, b: Vec3) f32 {
    const x = a.x - b.x;
    const y = a.y - b.y;
    const z = a.z - b.z;
    return @sqrt(x * x + y * y + z * z);
}
fn approxEqual(a: Vec3, b: Vec3) bool {
    const x = a.x - b.x;
    const y = a.y - b.y;
    const z = a.z - b.z;
    return x * x + y * y + z * z < 9.99999944e-11;
}
fn clamp01(v: f32) f32 {
    return if (v < 0) 0 else if (v > 1) 1 else v;
}

// ---- projectile control point ----------------------------------------------------------------------------------

pub const CurveType = enum(u8) { circle = 0, parabola = 1 };

/// True when the curve bends sideways on a straight vertical shot, so the host must draw a random sign.
pub fn projectileNeedsRandomSign(origin: Vec3, target: Vec3) bool {
    return truncInt(origin.x) == truncInt(target.x) and truncInt(origin.y) != truncInt(target.y);
}

/// Quadratic Bezier control point for a projectile. `random_sign` is +1 or -1, used only on vertical shots.
pub fn projectileControlPoint(origin: Vec3, target: Vec3, curve: CurveType, random_sign: i32) Vec3 {
    const offset: f32 = 0.5;
    const center_x = (target.x + origin.x) / 2;
    const center_y = (target.y + origin.y) / 2;
    var center: Vec3 = .{ .x = center_x, .y = center_y, .z = 0 };
    if (truncInt(origin.x) == truncInt(target.x)) {
        if (truncInt(origin.y) == truncInt(target.y)) return origin;
        center.y = if (curve == .circle) center_y else center_y * 0.25;
        center.x += @as(f32, @floatFromInt(random_sign)) * offset;
    } else if (truncInt(origin.y) == truncInt(target.y)) {
        center.y += offset;
    } else {
        center.x += if (target.x > origin.x) offset else -offset;
    }
    return add(origin, sub(center, origin));
}

fn truncInt(v: f32) i64 {
    if (math.isNan(v)) return 0;
    return @intFromFloat(@trunc(std.math.clamp(v, -9e18, 9e18)));
}

// ---- tests -----------------------------------------------------------------------------------------------------

fn bitsI(f: f32) i32 {
    return if (math.isNan(f)) 0x7FC00000 else @bitCast(f);
}

/// Within 2 ULP on finite non-zero values of equal sign; everything else exact (same rule as the GabCore test).
fn withinTwoUlps(expected: i32, actual: f32) bool {
    const ab = bitsI(actual);
    if (expected == ab) return true;
    const e: f32 = @bitCast(expected);
    if (!math.isFinite(e) or !math.isFinite(actual) or e == 0 or actual == 0) return false;
    if ((expected < 0) != (ab < 0)) return false;
    const diff = @as(i64, expected) - @as(i64, ab);
    return @abs(diff) <= 2;
}

const BackCase = struct { f32, f32, i32, i32 };
const back_cases = [_]BackCase{
    .{ -0.5, 0, -1107296256, -1072168960 },
    .{ -0.5, 1.70158, -1086105080, -1064746557 },
    .{ -0.5, 3, -1080033280, -1061683200 },
    .{ 0, 0, 0, 0 },
    .{ 0, 1.70158, -2147483648, 0 },
    .{ 0, 3, -2147483648, 0 },
    .{ 0.1, 0, 981668463, 1049280645 },
    .{ 0.1, 1.70158, -1133869518, 1053905386 },
    .{ 0.1, 3, -1126892044, 1057199491 },
    .{ 0.5, 0, 1040187392, 1063256064 },
    .{ 0.5, 1.70158, -1112302912, 1066088876 },
    .{ 0.5, 3, -1098907648, 1067450368 },
    .{ 1, 0, 1065353216, 1065353216 },
    .{ 1, 1.70158, 1065353216, 1065353216 },
    .{ 1, 3, 1065353216, 1065353216 },
    .{ 1.5, 0, 1079508992, 1066401792 },
    .{ 1.5, 1.70158, 1084834243, 1071754500 },
    .{ 1.5, 3, 1087897600, 1074790400 },
};

// Golden: native-golden.json `ease-InBack-*` / `ease-OutBack-*` (2 ULP).
test "back easing golden" {
    for (back_cases) |c| {
        try std.testing.expect(withinTwoUlps(c[2], backIn(c[0], c[1])));
        try std.testing.expect(withinTwoUlps(c[3], backOut(c[0], c[1])));
    }
}

test "ease endpoints" {
    const all = [_]Ease{
        .linear,      .in_sine,      .out_sine,      .in_out_sine,    .in_quad,     .out_quad,     .in_out_quad,
        .in_cubic,    .out_cubic,    .in_out_cubic,  .in_quart,       .out_quart,   .in_out_quart, .in_quint,
        .out_quint,   .in_out_quint, .in_expo,       .out_expo,       .in_out_expo, .in_circ,      .out_circ,
        .in_out_circ, .in_elastic,   .out_elastic,   .in_out_elastic, .in_back,     .out_back,     .in_out_back,
        .in_bounce,   .out_bounce,   .in_out_bounce,
    };
    for (all) |e| {
        try std.testing.expectApproxEqAbs(@as(f32, 0), evaluate(e, 0), 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 1), evaluate(e, 1), 1e-4);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), evaluate(.in_out_quad, 0.5), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), evaluate(.in_out_back, 0.5), 1e-6);
    try std.testing.expectEqual(evaluate(.out_quad, 0.3), evaluate(.unset, 0.3));
}

const PathGolden = struct { length: i32, pts: [8][3]i32, dist: []const i32 };

const path_golden = [_]PathGolden{
    .{ .length = 1084227584, .pts = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 975477622, 979073523, 0 }, .{ 1061148258, 1065339011, 0 }, .{ 1069546606, 1073740606, 0 }, .{ 1076681024, 1080456960, 0 }, .{ 1077936128, 1082130432, 0 }, .{ 1077936128, 1082130432, 0 } }, .dist = &.{ 0, 1065353216 } },
    .{ .length = 1092760603, .pts = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 982133004, 991103893, 976110952 }, .{ 1063532470, 1074395800, 1064818967 }, .{ 1057621772, 1077332850, 1078040152 }, .{ -1077961904, 1068363592, 1086740910 }, .{ -1073741824, 1065353216, 1088421888 }, .{ -1073741824, 1065353216, 1088421888 } }, .dist = &.{ 0, 1053174794, 1065353216 } },
    .{ .length = 1065353199, .pts = .{ .{ 897988541, 0, 0 }, .{ 897988541, 0, 0 }, .{ 962365009, 0, 0 }, .{ 1048561842, 0, 0 }, .{ 1056963408, 0, 0 }, .{ 1063679745, 0, 0 }, .{ 1065353216, 0, 0 }, .{ 1065353216, 0, 0 } }, .dist = &.{ 0, 1065353216 } },
    .{ .length = 0, .pts = .{ .{ 1073741824, 1073741824, 1073741824 }, .{ 1073741824, 1073741824, 1073741824 }, .{ 2143289344, 2143289344, 2143289344 }, .{ 2143289344, 2143289344, 2143289344 }, .{ 2143289344, 2143289344, 2143289344 }, .{ 2143289344, 2143289344, 2143289344 }, .{ 1073741824, 1073741824, 1073741824 }, .{ 1073741824, 1073741824, 1073741824 } }, .dist = &.{ 2143289344, 2143289344 } },
};

test "catmull-rom path golden (2 ULP)" {
    const gpa = std.testing.allocator;
    const v = struct {
        fn f(x: f32, y: f32, z: f32) Vec3 {
            return .{ .x = x, .y = y, .z = z };
        }
    }.f;
    const route0 = [_]Vec3{ v(0, 0, 0), v(3, 4, 0) };
    const route1 = [_]Vec3{ v(0, 0, 0), v(1, 3, 2), v(-2, 1, 7) };
    const route2 = [_]Vec3{ v(0.000001, 0, 0), v(1, 0, 0) };
    const route3 = [_]Vec3{ v(2, 2, 2), v(2, 2, 2) };
    const routes = [_][]const Vec3{ &route0, &route1, &route2, &route3 };
    const starts = [_]Vec3{ v(0, 0, 0), v(0, 0, 0), v(0, 0, 0), v(2, 2, 2) };
    const ts = [_]f32{ -1, 0, 0.001, 0.25, 0.5, 0.9, 1, 2 };
    for (path_golden, routes, starts) |g, route, start| {
        var p = try CatmullRomPath.init(gpa, start, route);
        defer p.deinit(gpa);
        try std.testing.expect(withinTwoUlps(g.length, p.length));
        for (ts, g.pts) |t, e| {
            const got = p.evaluate(t);
            try std.testing.expect(withinTwoUlps(e[0], got.x));
            try std.testing.expect(withinTwoUlps(e[1], got.y));
            try std.testing.expect(withinTwoUlps(e[2], got.z));
        }
        for (g.dist, 0..) |e, i| try std.testing.expect(withinTwoUlps(e, p.normalizedDistanceAt(i)));
    }
}

test "catmull-rom rejects degenerate input" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidArgument, CatmullRomPath.init(gpa, .{ .x = 0, .y = 0, .z = 0 }, &.{}));
    try std.testing.expectError(error.InvalidArgument, CatmullRomPath.init(gpa, .{ .x = 0, .y = 0, .z = 0 }, &.{.{ .x = 0, .y = 0, .z = 0 }}));
}

const ProjCase = struct { u8, u8, [3]i32, u8 };
const projectile_cases = [_]ProjCase{
    .{ 0, 0, .{ -1090519040, 1069547520, 0 }, 1 },
    .{ 0, 1, .{ -1090519040, -1077936128, 0 }, 1 },
    .{ 0, 2, .{ 1069547520, 1056964608, 0 }, 0 },
    .{ 0, 3, .{ -1073741824, 1065353216, 0 }, 0 },
    .{ 0, 4, .{ 0, 0, 1084227584 }, 0 },
    .{ 1, 0, .{ -1090519040, 1052770304, 0 }, 1 },
    .{ 1, 1, .{ -1090519040, -1094713344, 0 }, 1 },
    .{ 1, 2, .{ 1069547520, 1056964608, 0 }, 0 },
    .{ 1, 3, .{ -1073741824, 1065353216, 0 }, 0 },
    .{ 1, 4, .{ 0, 0, 1084227584 }, 0 },
};

// Golden: native-golden.json `bezier-*` (origin (0,0,5); the seeded draw returned -1 where `bezier-draw` is 1).
test "projectile control point golden" {
    const targets = [_]Vec3{
        .{ .x = 0, .y = 3, .z = 0 },  .{ .x = 0, .y = -3, .z = 0 },    .{ .x = 3, .y = 0, .z = 0 },
        .{ .x = -3, .y = 2, .z = 0 }, .{ .x = 0.1, .y = 0.1, .z = 2 },
    };
    const origin: Vec3 = .{ .x = 0, .y = 0, .z = 5 };
    for (projectile_cases) |c| {
        const target = targets[c[1]];
        try std.testing.expectEqual(c[3] == 1, projectileNeedsRandomSign(origin, target));
        const curve: CurveType = if (c[0] == 0) .circle else .parabola;
        const p = projectileControlPoint(origin, target, curve, -1);
        try std.testing.expectEqual(c[2][0], bitsI(p.x));
        try std.testing.expectEqual(c[2][1], bitsI(p.y));
        try std.testing.expectEqual(c[2][2], bitsI(p.z));
    }
}

test {
    _ = motions;
    _ = curves;
    _ = pose;
    _ = arc;
    _ = @import("count.zig");
    _ = @import("group.zig");
    _ = reward_flight;
}

fn nextDown(x: f32) f32 {
    return @bitCast(@as(u32, @bitCast(x)) - 1);
}

fn nextUp(x: f32) f32 {
    return @bitCast(@as(u32, @bitCast(x)) + 1);
}

test "every ease for a whole vector gives the bits of the scalar ease" {
    var samples: std.ArrayList(f32) = .empty;
    defer samples.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;
    // A dense sweep, the ends, subnormals and values just under 1.
    for (0..20_001) |i| try samples.append(gpa, @as(f32, @floatFromInt(i)) / 20_000);
    var k: u32 = 1;
    while (k <= 64) : (k += 1) {
        try samples.append(gpa, @as(f32, @bitCast(k))); // subnormals
        try samples.append(gpa, @as(f32, @bitCast(0x0080_0000 + k))); // just above the smallest normal
        var x: f32 = 1;
        for (0..k) |_| x = nextDown(x);
        try samples.append(gpa, x);
    }
    // The piece boundaries of the bounce, the halves and the exponential cut-offs, with their neighbours.
    const edges = [_]f32{ 1.0 / 2.75, 2.0 / 2.75, 2.5 / 2.75, 0.5, 0.25, 0.75, 0.1, 0.9, 1.0 / 3.0 };
    for (edges) |e| {
        var lo = e;
        var hi = e;
        for (0..8) |_| {
            try samples.append(gpa, lo);
            try samples.append(gpa, hi);
            lo = nextDown(lo);
            hi = nextUp(hi);
        }
        // The bounce evaluates at one minus these and at twice them minus one as well.
        try samples.append(gpa, 1 - e);
        try samples.append(gpa, 2 * e - 1);
        try samples.append(gpa, (1 - e) / 2);
    }
    var rng = @import("gk_rng").Rng.init(5);
    for (0..20_000) |_| try samples.append(gpa, rng.float01());
    // The step clamps to 0 to 1 before an ease runs, so nothing else is evaluated (a NaN from a square root of a negative
    // number has no fixed sign).
    var kept: usize = 0;
    for (samples.items) |x| {
        if (x >= 0 and x <= 1) {
            samples.items[kept] = x;
            kept += 1;
        }
    }
    samples.shrinkRetainingCapacity(kept);

    inline for (std.enums.values(Ease)) |ease| {
        inline for (.{ 4, 8 }) |n| {
            var at: usize = 0;
            while (at < samples.items.len) : (at += n) {
                var t: [n]f32 = undefined;
                for (&t, 0..) |*x, l| x.* = samples.items[(at + l) % samples.items.len];
                const v: [n]f32 = evaluateVec(ease, n, t);
                for (t, v) |x, y| {
                    const expected = evaluate(ease, x);
                    std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(y))) catch |err| {
                        std.debug.print("ease {s}, t = {x}: scalar {x}, vector {x}\n", .{ @tagName(ease), x, expected, y });
                        return err;
                    };
                }
            }
        }
    }
}
