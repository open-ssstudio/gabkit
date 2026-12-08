//! Fixed IEEE-754 algorithms for simulation and cross-target replay.
const sign64: u64 = 0x8000_0000_0000_0000;
const fraction64: u64 = 0x000f_ffff_ffff_ffff;
const one64: u64 = 0x3ff0_0000_0000_0000;
const infinity: f64 = @bitCast(@as(u64, 0x7ff0_0000_0000_0000));
const nan64: f64 = @bitCast(@as(u64, 0x7ff8_0000_0000_0000));
const nan32: f32 = @bitCast(@as(u32, 0x7fc0_0000));

const pi: f64 = 0x1.921fb54442d18p1;
const half_pi: f64 = 0x1.921fb54442d18p0;
const quarter_pi: f64 = 0x1.921fb54442d18p-1;
const two_over_pi: f64 = 0x1.45f306dc9c883p-1;

fn negative(x: f64) bool {
    return @as(u64, @bitCast(x)) & sign64 != 0;
}

fn magnitude(x: f64) f64 {
    return @bitCast(@as(u64, @bitCast(x)) & ~sign64);
}

fn signed(x: f64, negate: bool) f64 {
    return if (negate) -x else x;
}

fn narrow(x: f64) f32 {
    return if (x != x) nan32 else @floatCast(x);
}

fn horner(x: f64, comptime coefficients: []const f64) f64 {
    var result = coefficients[coefficients.len - 1];
    inline for (1..coefficients.len) |i| {
        result = coefficients[coefficients.len - 1 - i] + x * result;
    }
    return result;
}

// The argument and its rounded value must fit in i32 and convert back exactly.
fn nearestInt(x: f64) i32 {
    const integer: i32 = @intFromFloat(x);
    const fraction = x - @as(f64, @floatFromInt(integer));
    if (fraction > 0x1p-1 or (fraction == 0x1p-1 and integer & 1 != 0)) return integer + 1;
    if (fraction < -0x1p-1 or (fraction == -0x1p-1 and integer & 1 != 0)) return integer - 1;
    return integer;
}

const Reduced = struct { quadrant: u2, angle: f64 };

fn reduce(x: f64) Reduced {
    if (x <= quarter_pi) return .{ .quadrant = 0, .angle = x };
    if (x <= 0x1p20) {
        const n = nearestInt(x * two_over_pi);
        const k: f64 = @floatFromInt(n);
        // The high product and first subtraction are exact over this range.
        const angle = (x - k * 0x1.921fb544p0) - k * 0x1.0b4611a626331p-34;
        return .{ .quadrant = @truncate(@as(u32, @intCast(n))), .angle = angle };
    }

    // Payne–Hanek, with floor((2/pi) * 2^256). Only the quotient mod 4 and the signed fraction survive.
    const bits: u64 = @bitCast(x);
    const significand: u280 = (bits & fraction64) >> 29 | 0x80_0000;
    const exponent: i32 = @as(i32, @intCast(bits >> 52)) - 1023;
    const shift: u9 = @intCast(279 - exponent);
    const unit = @as(u280, 1) << shift;
    const scaled_angle = significand * 0xa2f9836e4e441529fc2757d1f534ddc0db6295993c439041fe5163abdebbc561;
    const fraction = scaled_angle & (unit - 1);
    const up = fraction >= unit >> 1;
    const quadrant = @as(u2, @truncate(scaled_angle >> shift)) +% @intFromBool(up);
    const distance = if (up) unit - fraction else fraction;
    const drop: u9 = @intCast(@max(227 - @as(i32, @intCast(@clz(distance))), 0));
    const leading: u53 = @intCast(distance >> drop);
    const scale = powerOfTwo(@as(i32, drop) - @as(i32, shift));
    const angle = @as(f64, @floatFromInt(leading)) * scale * half_pi;
    return .{ .quadrant = quadrant, .angle = signed(angle, up) };
}

const SinCos64 = struct { sin: f64, cos: f64 };
pub const SinCos = struct { sin: f32, cos: f32 };

fn sinePoly(r: f64) f64 {
    const r2 = r * r;
    return r + (r * r2) * horner(r2, &.{
        -0x1.5555555555555p-3, 0x1.1111111111111p-7,   -0x1.a01a01a01a01ap-13,
        0x1.71de3a556c734p-19, -0x1.ae64567f544e4p-26, 0x1.6124613a86d09p-33,
    });
}

fn cosinePoly(r: f64) f64 {
    const r2 = r * r;
    return 0x1p0 + r2 * horner(r2, &.{
        -0x1p-1,                0x1.5555555555555p-5,   -0x1.6c16c16c16c17p-10,
        0x1.a01a01a01a01ap-16,  -0x1.27e4fb7789f5cp-22, 0x1.1eed8eff8d898p-29,
        -0x1.93974a8c07c9dp-37,
    });
}

fn trig(x: f32) SinCos64 {
    const abs_x = magnitude(x);
    if (x != x or abs_x == infinity) return .{ .sin = nan64, .cos = nan64 };
    const reduced = reduce(abs_x);
    const sine = sinePoly(reduced.angle);
    const cosine = cosinePoly(reduced.angle);
    const pair: SinCos64 = switch (reduced.quadrant) {
        0 => .{ .sin = sine, .cos = cosine },
        1 => .{ .sin = cosine, .cos = -sine },
        2 => .{ .sin = -sine, .cos = -cosine },
        3 => .{ .sin = -cosine, .cos = sine },
    };
    return .{ .sin = signed(pair.sin, negative(x)), .cos = pair.cos };
}

pub fn sin(x: f32) f32 {
    // The value `trig(x).sin` has, with only the polynomial of the quadrant evaluated.
    const abs_x = magnitude(x);
    if (x != x or abs_x == infinity) return nan32;
    const reduced = reduce(abs_x);
    const v: f64 = switch (reduced.quadrant) {
        0 => sinePoly(reduced.angle),
        1 => cosinePoly(reduced.angle),
        2 => -sinePoly(reduced.angle),
        3 => -cosinePoly(reduced.angle),
    };
    return narrow(signed(v, negative(x)));
}

pub fn cos(x: f32) f32 {
    const abs_x = magnitude(x);
    if (x != x or abs_x == infinity) return nan32;
    const reduced = reduce(abs_x);
    const v: f64 = switch (reduced.quadrant) {
        0 => cosinePoly(reduced.angle),
        1 => -sinePoly(reduced.angle),
        2 => -cosinePoly(reduced.angle),
        3 => sinePoly(reduced.angle),
    };
    return narrow(v);
}

// ---- the same functions for whole vectors --------------------------------------------------------------------------
//
// `sinV`, `cosV` and `exp2V` give, in every lane, the bits of `sin`, `cos` and `exp2` for that lane's argument: the same
// binary64 operations in the same order (no fused multiply-add), with every branch turned into a selection between both
// sides. NaN and infinite lanes are selected as the canonical NaN (or the value of `exp2`), and the trigonometric
// functions send lanes above 2^20 in magnitude, where the reduction needs big integers, to the scalar function.

fn hornerV(comptime n: usize, x: @Vector(n, f64), comptime coefficients: []const f64) @Vector(n, f64) {
    var result: @Vector(n, f64) = @splat(coefficients[coefficients.len - 1]);
    inline for (1..coefficients.len) |i| {
        result = @as(@Vector(n, f64), @splat(coefficients[coefficients.len - 1 - i])) + x * result;
    }
    return result;
}

fn nearestIntV(comptime n: usize, x: @Vector(n, f64)) @Vector(n, i32) {
    const integer: @Vector(n, i32) = @intFromFloat(x);
    const fraction = x - @as(@Vector(n, f64), @floatFromInt(integer));
    const odd = (integer & @as(@Vector(n, i32), @splat(1))) != @as(@Vector(n, i32), @splat(0));
    const half: @Vector(n, f64) = @splat(0x1p-1);
    const up = (fraction > half) | ((fraction == half) & odd);
    const down = (fraction < -half) | ((fraction == -half) & odd);
    const one: @Vector(n, i32) = @splat(1);
    const zero: @Vector(n, i32) = @splat(0);
    return integer + @select(i32, up, one, zero) - @select(i32, down, one, zero);
}

fn sinePolyV(comptime n: usize, r: @Vector(n, f64)) @Vector(n, f64) {
    const r2 = r * r;
    return r + (r * r2) * hornerV(n, r2, &.{
        -0x1.5555555555555p-3, 0x1.1111111111111p-7,   -0x1.a01a01a01a01ap-13,
        0x1.71de3a556c734p-19, -0x1.ae64567f544e4p-26, 0x1.6124613a86d09p-33,
    });
}

fn cosinePolyV(comptime n: usize, r: @Vector(n, f64)) @Vector(n, f64) {
    const r2 = r * r;
    return @as(@Vector(n, f64), @splat(0x1p0)) + r2 * hornerV(n, r2, &.{
        -0x1p-1,                0x1.5555555555555p-5,   -0x1.6c16c16c16c17p-10,
        0x1.a01a01a01a01ap-16,  -0x1.27e4fb7789f5cp-22, 0x1.1eed8eff8d898p-29,
        -0x1.93974a8c07c9dp-37,
    });
}

fn narrowV(comptime n: usize, x: @Vector(n, f64)) @Vector(n, f32) {
    return @select(f32, x != x, @as(@Vector(n, f32), @splat(nan32)), @as(@Vector(n, f32), @floatCast(x)));
}

/// The polynomials of the reduced argument of `x` (the magnitude, at most 2^20 and finite), and the quadrant.
fn reduceV(comptime n: usize, x: @Vector(n, f64)) struct { quadrant: @Vector(n, u32), sine: @Vector(n, f64), cosine: @Vector(n, f64) } {
    const Vd = @Vector(n, f64);
    const small = x <= @as(Vd, @splat(quarter_pi));
    const m = nearestIntV(n, x * @as(Vd, @splat(two_over_pi)));
    const k: Vd = @floatFromInt(m);
    const reduced = (x - k * @as(Vd, @splat(0x1.921fb544p0))) - k * @as(Vd, @splat(0x1.0b4611a626331p-34));
    const angle = @select(f64, small, x, reduced);
    const q: @Vector(n, u32) = @bitCast(@select(i32, small, @as(@Vector(n, i32), @splat(0)), m));
    return .{ .quadrant = q & @as(@Vector(n, u32), @splat(3)), .sine = sinePolyV(n, angle), .cosine = cosinePolyV(n, angle) };
}

fn negateV(comptime n: usize, v: @Vector(n, f64), neg: @Vector(n, bool)) @Vector(n, f64) {
    return @select(f64, neg, -v, v);
}

/// `sin` of every lane of `x`, bit for bit what `sin` gives for that lane.
pub fn sinV(comptime n: usize, x: @Vector(n, f32)) @Vector(n, f32) {
    const Vd = @Vector(n, f64);
    const xd: Vd = x;
    const abs_x = @abs(xd);
    const special = (x != x) | (abs_x == @as(Vd, @splat(infinity)));
    const big = abs_x > @as(Vd, @splat(0x1p20));
    const odd = special | big;
    const r = reduceV(n, @select(f64, odd, @as(Vd, @splat(0)), abs_x));
    const q = r.quadrant;
    const q0 = q == @as(@Vector(n, u32), @splat(0));
    const q1 = q == @as(@Vector(n, u32), @splat(1));
    const q2 = q == @as(@Vector(n, u32), @splat(2));
    const v = @select(f64, q0, r.sine, @select(f64, q1, r.cosine, @select(f64, q2, -r.sine, -r.cosine)));
    const sign: @Vector(n, u32) = @as(@Vector(n, u32), @bitCast(x)) >> @as(@Vector(n, u5), @splat(31));
    var out = @select(f32, special, @as(@Vector(n, f32), @splat(nan32)), narrowV(n, negateV(n, v, sign != @as(@Vector(n, u32), @splat(0)))));
    if (@reduce(.Or, big & !special)) {
        var arr: [n]f32 = out;
        const xs: [n]f32 = x;
        const fix: [n]bool = big & !special;
        for (0..n) |l| if (fix[l]) {
            arr[l] = sin(xs[l]);
        };
        out = arr;
    }
    return out;
}

/// `cos` of every lane of `x`, bit for bit what `cos` gives for that lane.
pub fn cosV(comptime n: usize, x: @Vector(n, f32)) @Vector(n, f32) {
    const Vd = @Vector(n, f64);
    const xd: Vd = x;
    const abs_x = @abs(xd);
    const special = (x != x) | (abs_x == @as(Vd, @splat(infinity)));
    const big = abs_x > @as(Vd, @splat(0x1p20));
    const odd = special | big;
    const r = reduceV(n, @select(f64, odd, @as(Vd, @splat(0)), abs_x));
    const q = r.quadrant;
    const q0 = q == @as(@Vector(n, u32), @splat(0));
    const q1 = q == @as(@Vector(n, u32), @splat(1));
    const q2 = q == @as(@Vector(n, u32), @splat(2));
    const v = @select(f64, q0, r.cosine, @select(f64, q1, -r.sine, @select(f64, q2, -r.cosine, r.sine)));
    var out = @select(f32, special, @as(@Vector(n, f32), @splat(nan32)), narrowV(n, v));
    if (@reduce(.Or, big & !special)) {
        var arr: [n]f32 = out;
        const xs: [n]f32 = x;
        const fix: [n]bool = big & !special;
        for (0..n) |l| if (fix[l]) {
            arr[l] = cos(xs[l]);
        };
        out = arr;
    }
    return out;
}

/// `exp2` of every lane of `x`, bit for bit what `exp2` gives for that lane.
pub fn exp2V(comptime n: usize, x: @Vector(n, f32)) @Vector(n, f32) {
    const Vd = @Vector(n, f64);
    const is_nan = x != x;
    const high = x >= @as(@Vector(n, f32), @splat(128));
    const low = x < @as(@Vector(n, f32), @splat(-150));
    const common = !(is_nan | high | low);
    const xd: Vd = @select(f32, common, x, @as(@Vector(n, f32), @splat(0)));
    const m = nearestIntV(n, xd);
    const r = (xd - @as(Vd, @floatFromInt(m))) * @as(Vd, @splat(ln2));
    const e = hornerV(n, r, &exp_taylor);
    const biased: @Vector(n, u64) = @intCast(m + @as(@Vector(n, i32), @splat(1023)));
    const scale: Vd = @bitCast(biased << @as(@Vector(n, u6), @splat(52)));
    const value = narrowV(n, e * scale);
    return @select(f32, is_nan, @as(@Vector(n, f32), @splat(nan32)), @select(f32, high, @as(@Vector(n, f32), @splat(@floatCast(infinity))), @select(f32, low, @as(@Vector(n, f32), @splat(0)), value)));
}

pub fn sincos(x: f32) SinCos {
    const pair = trig(x);
    return .{ .sin = narrow(pair.sin), .cos = narrow(pair.cos) };
}

fn atanUnit(x: f64) f64 {
    var r = x;
    var center: f64 = 0x0p0;
    if (x >= 0x1.8p-1) {
        r = (x - 0x1p0) / (x + 0x1p0);
        center = quarter_pi;
    } else if (x >= 0x1p-2) {
        r = (x - 0x1p-1) / (0x1p0 + x * 0x1p-1);
        center = 0x1.dac670561bb4fp-2;
    }
    const r2 = r * r;
    return center + (r + (r * r2) * horner(r2, &.{
        -0x1.5555555555555p-2, 0x1.999999999999ap-3,  -0x1.2492492492492p-3,
        0x1.c71c71c71c71cp-4,  -0x1.745d1745d1746p-4, 0x1.3b13b13b13b14p-4,
        -0x1.1111111111111p-4, 0x1.e1e1e1e1e1e1ep-5,  -0x1.af286bca1af28p-5,
        0x1.8618618618618p-5,  -0x1.642c8590b2164p-5,
    }));
}

pub fn atan(x: f32) f32 {
    if (x != x) return nan32;
    const abs_x = magnitude(x);
    const angle = if (abs_x > 0x1p0) half_pi - atanUnit(0x1p0 / abs_x) else atanUnit(abs_x);
    return @floatCast(signed(angle, negative(x)));
}

pub fn atan2(y: f32, x: f32) f32 {
    if (x != x or y != y) return nan32;
    const abs_y = magnitude(y);
    const abs_x = magnitude(x);
    const angle = if (abs_y == 0x0p0 or (abs_x == infinity and abs_y != infinity))
        (if (negative(x)) pi else 0x0p0)
    else if (abs_x == 0x0p0 or (abs_y == infinity and abs_x != infinity))
        half_pi
    else blk: {
        const acute = if (abs_y == abs_x)
            quarter_pi
        else if (abs_y > abs_x)
            half_pi - atanUnit(abs_x / abs_y)
        else
            atanUnit(abs_y / abs_x);
        break :blk if (negative(x)) pi - acute else acute;
    };
    return @floatCast(signed(angle, negative(y)));
}

pub fn sqrt(x: f32) f32 {
    // Keep invalid inputs away from hardware sqrt, which can choose a different NaN sign.
    const bits: u32 = @bitCast(x);
    if (bits == 0x8000_0000) return x;
    if (bits > 0x7f80_0000) return nan32;
    return @sqrt(x);
}

const ln2: f64 = 0x1.62e42fefa39efp-1;
const ln2_tail: f64 = 0x1.abc9e3b39803fp-56;
const log2_e: f64 = 0x1.71547652b82fep0;

const Split = struct { hi: f64, lo: f64 };

fn sum(a: f64, b: f64) Split {
    const hi = a + b;
    const from_b = hi - a;
    return .{ .hi = hi, .lo = (a - (hi - from_b)) + (b - from_b) };
}

// Clear 27 significand bits so the product of the high parts is exact.
fn highPart(x: f64) f64 {
    return @bitCast(@as(u64, @bitCast(x)) & ~@as(u64, 0x07ff_ffff));
}

fn product(a: f64, b: f64) Split {
    const hi = a * b;
    const a_hi = highPart(a);
    const b_hi = highPart(b);
    const a_lo = a - a_hi;
    const b_lo = b - b_hi;
    const lo = (((a_hi * b_hi - hi) + a_hi * b_lo) + a_lo * b_hi) + a_lo * b_lo;
    return .{ .hi = hi, .lo = lo };
}

fn logPositive(x: f64) Split {
    const subnormal = x < 0x1p-1022;
    const normalized = if (subnormal) x * 0x1p52 else x;
    const bits: u64 = @bitCast(normalized);
    var exponent = @as(i32, @intCast(bits >> 52)) - 1023 - @as(i32, if (subnormal) 52 else 0);
    var m: f64 = @bitCast((bits & fraction64) | one64);
    if (m > 0x1.6a09e667f3bcdp0) {
        m *= 0x1p-1;
        exponent += 1;
    }

    const numerator = m - 0x1p0;
    const denominator = sum(m, 0x1p0);
    const z = numerator / denominator.hi;
    const p = product(z, denominator.hi);
    const correction = (((numerator - p.hi) - p.lo) - z * denominator.lo) / denominator.hi;
    const z2 = z * z;
    const tail = (z * z2) * horner(z2, &.{
        0x1.5555555555555p-2, 0x1.999999999999ap-3, 0x1.2492492492492p-3,
        0x1.c71c71c71c71cp-4, 0x1.745d1745d1746p-4, 0x1.3b13b13b13b14p-4,
        0x1.1111111111111p-4, 0x1.e1e1e1e1e1e1ep-5, 0x1.af286bca1af28p-5,
        0x1.8618618618618p-5, 0x1.642c8590b2164p-5,
    });
    const log_m = sum(0x1p1 * z, 0x1p1 * (tail + correction / (0x1p0 - z2)));
    const e: f64 = @floatFromInt(exponent);
    const log_scale = product(e, ln2);
    const log_x = sum(log_scale.hi, log_m.hi);
    return .{ .hi = log_x.hi, .lo = (log_x.lo + log_m.lo) + (log_scale.lo + e * ln2_tail) };
}

// Only normal binary64 powers of two.
fn powerOfTwo(exponent: i32) f64 {
    const biased: u64 = @intCast(exponent + 1023);
    return @bitCast(biased << 52);
}

fn expSplit(x: Split) f64 {
    if (x.hi > 0x1.8p9) return infinity;
    if (x.hi < -0x1.8p9) return 0x0p0;

    const n = nearestInt(x.hi * log2_e);
    const k: f64 = @floatFromInt(n);
    const multiple = product(k, ln2);
    const difference = sum(x.hi, -multiple.hi);
    const r = difference.hi + ((difference.lo + x.lo) - (multiple.lo + k * ln2_tail));
    const polynomial = horner(r, &.{
        0x1p-1,                0x1.5555555555555p-3,  0x1.5555555555555p-5,
        0x1.1111111111111p-7,  0x1.6c16c16c16c17p-10, 0x1.a01a01a01a01ap-13,
        0x1.a01a01a01a01ap-16, 0x1.71de3a556c734p-19, 0x1.27e4fb7789f5cp-22,
        0x1.ae64567f544e4p-26, 0x1.1eed8eff8d898p-29, 0x1.6124613a86d09p-33,
        0x1.93974a8c07c9dp-37, 0x1.ae7f3e733b81fp-41,
    });
    const value = 0x1p0 + (r + (r * r) * polynomial);
    if (n > 1023) return (value * powerOfTwo(n - 1023)) * 0x1p1023;
    if (n < -1022) return (value * powerOfTwo(n + 1022)) * 0x1p-1022;
    return value * powerOfTwo(n);
}

const Parity = enum { fractional, even, odd };

fn parity(x: f64) Parity {
    const bits: u64 = @bitCast(magnitude(x));
    const exponent = @as(i32, @intCast(bits >> 52)) - 1023;
    if (exponent < 0) return if (bits == 0) .even else .fractional;
    if (exponent > 52) return .even;
    const shift: u6 = @intCast(52 - exponent);
    const significand = (bits & fraction64) | 0x0010_0000_0000_0000;
    if (significand & ((@as(u64, 1) << shift) - 1) != 0) return .fractional;
    return if ((significand >> shift) & 1 != 0) .odd else .even;
}

/// 2^x for the eases and anything else that only needs base two, in binary32. A binary64 Taylor polynomial of e^r on the
/// reduced argument (error about 1e-16, far below half a binary32 ulp) scaled by an exact power of two: no logarithm and
/// no double-double work, so it is several times cheaper than `pow(2, x)`, and deterministic like the rest of this file
/// (basic binary64 arithmetic only). It can differ from `pow(2, x)` in the last bit when the true value is within about
/// 1e-9 ulp of a rounding boundary; `exp2_64` is the accurate binary64 version.
pub fn exp2(x: f32) f32 {
    if (x != x) return nan32;
    if (x >= 128) return @floatCast(infinity);
    if (x < -150) return 0;
    const xd: f64 = x;
    const n = nearestInt(xd);
    const r = (xd - @as(f64, @floatFromInt(n))) * ln2;
    const e = horner(r, &exp_taylor);
    return narrow(e * powerOfTwo(n));
}

const exp_taylor = blk: {
    var c: [13]f64 = undefined;
    var term: f64 = 1;
    for (&c, 0..) |*v, k| {
        if (k != 0) term /= @as(f64, @floatFromInt(k));
        v.* = term;
    }
    break :blk c;
};

pub fn exp2_64(x: f64) f64 {
    if (x != x) return nan64;
    if (x == infinity) return infinity;
    if (x == -infinity) return 0x0p0;
    // 2^x = e^(x ln 2): the product keeps the rounding error of ln2 in `lo`.
    const p = product(x, ln2);
    return expSplit(.{ .hi = p.hi, .lo = p.lo + x * ln2_tail });
}

pub fn pow(x: f32, y: f32) f32 {
    return narrow(pow64(x, y));
}

pub fn pow64(x: f64, y: f64) f64 {
    if (y == 0x0p0 or x == 0x1p0) return 0x1p0;
    if (x != x or y != y) return nan64;
    const abs_x = magnitude(x);
    const abs_y = magnitude(y);
    if (abs_y == infinity) {
        if (abs_x == 0x1p0) return 0x1p0;
        return if ((abs_x > 0x1p0) == (y > 0x0p0)) infinity else 0x0p0;
    }
    const y_parity = if (negative(x)) parity(y) else .even;
    const negate = negative(x) and y_parity == .odd;
    if (abs_x == 0x0p0 or abs_x == infinity) {
        const infinite = (abs_x == infinity) == (y > 0x0p0);
        return signed(if (infinite) infinity else 0x0p0, negate);
    }
    if (y_parity == .fractional) return nan64;
    if (abs_x == 0x1p0 or abs_y < 0x1p-65) return signed(0x1p0, negate);
    if (y == 0x1p0) return x;
    if (y == 0x1p1) return x * x;
    if (y == 0x1p-1) return @sqrt(x);
    if (abs_y >= 0x1p64) return if ((abs_x > 0x1p0) == (y > 0x0p0)) infinity else 0x0p0;
    const logarithm = logPositive(abs_x);
    const p = product(y, logarithm.hi);
    return signed(expSplit(.{ .hi = p.hi, .lo = p.lo + y * logarithm.lo }), negate);
}

fn round(x: f32, comptime ties_away: bool) f32 {
    if (x != x) return nan32;
    const abs_x = magnitude(x);
    if (abs_x >= 0x1p23) return x;
    const integer: u32 = @intFromFloat(abs_x);
    const fraction = abs_x - @as(f64, @floatFromInt(integer));
    const up = fraction > 0x1p-1 or (fraction == 0x1p-1 and (ties_away or integer & 1 != 0));
    const rounded: f32 = @floatFromInt(integer + @intFromBool(up));
    return if (negative(x)) -rounded else rounded;
}

pub fn roundHalfEven(x: f32) f32 {
    return round(x, false);
}

pub fn roundHalfAway(x: f32) f32 {
    return round(x, true);
}

fn toIntSat(comptime T: type, x: f64, comptime bound: f64) T {
    if (x != x) return 0;
    const minimum: T = @intFromFloat(-bound);
    if (x >= bound) return ~minimum;
    if (x <= -bound) return minimum;
    return @intFromFloat(x);
}

pub fn toI32Sat(x: f64) i32 {
    return toIntSat(i32, x, 0x1p31);
}

pub fn toI64Sat(x: f64) i64 {
    return toIntSat(i64, x, 0x1p63);
}

pub fn lerp(a: f32, b: f32, t: f32) f32 {
    const result = a + (b - a) * t;
    return if (result != result) nan32 else result;
}
