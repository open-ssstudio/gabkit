# Deterministic float math

`gabkit.numeric.dmath` defines the result bits for simulation math shared by Zig and a
language mirror. Each call is pure and allocation-free. The contract assumes IEEE-754
round-to-nearest, ties-to-even, gradual underflow, and separate rounding after each
operation at its declared width. The f32 transcendental target is within 1 ulp of the
correctly rounded result. `sqrt` is correctly rounded. `pow64` provides deterministic
binary64 results with no 1-ulp guarantee.

| Signature | Result |
|---|---|
| `sin(x: f32)`, `cos(x: f32)`, `sincos(x: f32)` | Radian sine and cosine. The pair has fields `sin` and `cos` in that order and matches the individual calls bit for bit. |
| `atan(x: f32)`, `atan2(y: f32, x: f32)` | Radian angles in [−π/2, π/2] and [−π, π] respectively. |
| `pow(x: f32, y: f32)`, `pow64(x: f64, y: f64)` | Base raised to exponent. The f32 form widens both inputs and narrows the binary64 result. |
| `sqrt(x: f32)` | IEEE binary32 square root. |
| `roundHalfEven(x: f32)`, `roundHalfAway(x: f32)` | Round to an integral f32. Midpoints go to even (the default for C# `MathF.Round`) or away from zero (Zig `@round`). |
| `toI32Sat(x: f64)`, `toI64Sat(x: f64)` | Truncate toward zero and clamp to the signed integer range, matching .NET 9+ float-to-int conversion. NaN yields zero. Widen f32 inputs exactly. |
| `lerp(a: f32, b: f32, t: f32)` | Evaluate `a + (b - a) * t` with three separate binary32 operations. |

## Algorithms

The [Zig source](../src/numeric/dmath.zig) is normative for coefficients, bit constants,
evaluation order and branches. All coefficients are binary64 hexadecimal literals.
Horner evaluation starts at the highest degree and performs one multiplication and
one addition for each subsequent coefficient.

- **Sine and cosine.** Reduce the input magnitude with [`reduce`](../src/numeric/dmath.zig#L49).
  Through π/4, use the input directly. Through `0x1p20`, use Cody–Waite with the nearest
  integer to the binary64 product with `2/π` and subtract two multiples of the split π/2.
  The high multiple fits in 53 significand bits and its subtraction from the input is
  exact in this interval. The low multiple and final subtraction round in binary64.
  Above `0x1p20`, including the largest finite f32, multiply the 24-bit input significand
  by the truncated 256-bit fixed-point `2/π` constant. The scaled product gives the
  quadrant modulo four and the signed distance from the nearest integer, with ties
  toward the larger integer. Retain the leading 53 bits of the distance and scale by
  a power of two, then multiply by the binary64 π/2. Evaluate the sine and cosine Taylor
  polynomials through degrees 13 and 14 in the reduced interval near [−π/4, π/4].
  The quadrant determines the swap and signs. The original input sign applies to sine.
- **Arctangent.** [`atanUnit`](../src/numeric/dmath.zig#L117) uses the tangent subtraction
  identity to center the ratio at 0, 1/2, or 1. The degree-23 odd Taylor polynomial
  approximates the residual angle for a reduced argument of magnitude at most 1/4.
  `atan` uses a reciprocal for magnitudes above one. `atan2` forms the ratio of the
  smaller magnitude to the larger one and reconstructs the angle in its quadrant.
- **Power.** [`logPositive` and `expSplit`](../src/numeric/dmath.zig#L198) are internal.
  Decompose the positive magnitude into `m * 2^e` with `m` near one, normalizing
  subnormals by `2^52`. With `z = (m - 1) / (m + 1)`, compute `log(m)` from
  `2 * atanh(z)` through degree 23. Correct the rounded quotient using the division
  residual and the derivative `1 / (1 - z*z)`. Keep high and low parts for the sum
  with `e * ln(2)` and for the multiplication by the exponent. Reduce that product by
  the nearest multiple of split ln(2), evaluate the degree-15 exponential polynomial,
  and scale by the binary power in the source order. The split for products clears
  the low 27 significand bits of each operand. Exponents 1, 2 and 1/2 have direct paths
  after the special-value checks. For other valid finite inputs with `|x| ≠ 1`,
  `|y| < 0x1p-65` rounds the magnitude to one and `|y| >= 0x1p64` forces overflow
  or underflow. Subnormal f64 outputs can incur an additional rounding on scaling.
- **Helpers.** [The helpers](../src/numeric/dmath.zig#L299) use truncating
  casts only inside their defined range. Rounding to an integral f32 uses the magnitude
  below `2^23`, tests the fractional part and restores the sign. Finite f32 magnitudes
  at or above `2^23` are already integral. `lerp` uses explicit operations because
  .NET 10's `Vector2.Lerp` uses `MultiplyAddEstimate`, which can fuse on some CPUs
  and change result bits.

## Special values

All NaN results have bits `7fc00000` (f32) or `7ff8000000000000` (f64), including
NaN inputs with other signs or payloads and arithmetic-generated NaNs in `lerp`.

- `sin(±0)`, `atan(±0)`, and `sqrt(±0)` preserve the input zero sign.
  `cos(±0)` is one. Sine and cosine of either infinity yield NaN.
  `atan(±∞)` yields ±π/2. Square root of a negative nonzero input yields NaN.
  Square root of positive infinity yields positive infinity. Rounding preserves
  infinities and the sign of a zero result.
- `atan2` propagates NaN canonically. Otherwise the result sign always comes from
  `y`, including underflow to zero. The table gives the result magnitude.
  All angle constants are narrowed to f32 after quadrants are resolved.

| `y` | `x` | Magnitude |
|---|---|---|
| ±0 | Positive sign, including +0 and +∞ | 0 |
| ±0 | Negative sign, including −0 and −∞ | π |
| Nonzero | ±0 | π/2 |
| Finite nonzero | +∞ / −∞ | 0 / π |
| ±∞ | Finite | π/2 |
| ±∞ | +∞ / −∞ | π/4 / 3π/4 |

- `pow` and `pow64` return one for exponents ±0 (including a NaN base) or a base
  of +1 (including a NaN exponent). Other NaN operands yield the canonical NaN.
  For infinite exponents, an absolute base of one yields one. Otherwise the result
  is +∞ if `|x| > 1` with exponent +∞ or `|x| < 1` with exponent −∞, and +0 in the
  two remaining cases. For nonzero finite exponents, a zero base yields infinity
  for negative exponents and zero for positive exponents. An infinite base yields
  zero for negative exponents and infinity for positive exponents. These results
  carry a negative sign only when the base has a negative sign and the exponent is
  an odd integer. A negative, finite, nonzero base with a finite fractional exponent
  yields NaN. For odd integer exponents, a negative finite base yields a negative
  result, including zero or infinity after underflow or overflow. Exponent parity
  is computed from the significand bits, including where consecutive integers cease
  to be representable.

## Mirroring and vectors

Use the same operation widths, parentheses and branch order. Decode exact float
constants with `BitConverter.Int32BitsToSingle` and `Int64BitsToDouble` in C#,
including signed zeros and canonical NaNs. Keep range reduction, polynomials, and
power intermediates in binary64. Preserve the binary32 operation boundaries in
`sqrt` and `lerp`. Use IEEE square root and explicit truncating casts only after
the required range checks. Disable flush-to-zero and use SSE2 or AArch64 arithmetic
without extended intermediates. Avoid FMA, fused or estimate APIs, reassociation
and platform `MathF`/`Math` transcendental functions. Integer arithmetic for large
trig reduction must preserve the full 280-bit product.

[The committed vectors](../src/numeric/dmath_vectors.txt) are ASCII with LF line
endings. Skip lines starting with `#`. Each remaining line has a case-sensitive
function name followed by its input bits and then output bits, separated by single
spaces. Hex words are lowercase, without a prefix, with eight digits for binary32
and i32 and 16 for binary64 and i64. Integers use two's complement. `atan2` inputs
are ordered `y x` and `sincos` outputs are ordered `sin cos`. `pow64` is all
binary64. Saturating conversions take binary64 and return the named integer type.
Every other input or output is binary32. Compare the raw words, including NaN and
signed zero. The byte comparison requires an LF checkout of this file.

`zig build test-numeric` regenerates the vectors in memory and checks the committed
bytes. The generator covers special values, multiples of π/4 through ±64π, dense
samples through ±2π, fixed-seed GabKit RNG samples, game-like power inputs and
saturation boundaries. Run `zig build dmath-vectors` to update the file deliberately.
