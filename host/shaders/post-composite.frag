#version 310 es
// The final post pass: world + bloom, exposure, tonemap, colour grade, vignette, flash, grain, posterize and dither, in
// that order (docs/host.md "Render targets and post-processing"), written opaque to the primary target. With a pixel-art
// world the same shader runs at the world target's size into the RGBA8 look target (the resolve pass) and the upscale
// pass (post-upscale.frag) puts that on the screen. Each effect is skipped by a uniform branch when its amount is
// neutral (the branch is uniform across the draw), so the legacy chain (bloom, grade, vignette, flash) is unchanged.
// Colour maths is mediump; coordinates, the LUT lookup, the integer hashes, the uniform block (a frame-index seed or
// 2^ev does not fit half precision) and the whole exposure + tonemap path stay highp (HDR values reach thousands, and
// their gamma 2.2 power far more than fp16 holds). The world sample is scrubbed first: NaN becomes 0 and values clamp to
// 65000, so a stray Inf from a material or an overflowing light sum cannot reach the tonemap or the screen.
//
// Tonemaps (written from the published descriptions, no code copied):
//  - Khronos PBR Neutral, the formula in the Khronos "PBR Neutral Tone Mapper" specification (Apache-2.0 reference
//    implementation; this is a rewrite from the formula, keeping its constants);
//  - Neutral 2D: the same curve without the 0.04 toe offset (a Fresnel term of PBR specular that sprite art does not have),
//    so everything below the shoulder start passes through unchanged and only the highlights are compressed;
//  - AgX: Troy Sobotka's AgX pipeline (inset matrix, log2 encode over -12.47393 .. 4.026069 stops, an S-shaped
//    contrast curve, outset matrix, the optional "punchy" look: power 1.35, saturation 1.4). The inset matrix is the
//    published AgX base matrix, the outset its inverse; the contrast curve is our own two-segment sigmoid with the
//    same pivot (scene 0.18 -> 0.5), so the result is close to Blender's AgX but not identical to it.
// Both run on linear light: the encoded world value is decoded with gamma 2.2 first, and the result is encoded again
// (AgX's curve already yields display values). Everything after the tonemap works in display space.
precision mediump float;
precision highp sampler2D;
precision highp int;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D world;
layout(set=2,binding=1) uniform sampler2D bloom;
layout(set=2,binding=2) uniform sampler2D lut;
layout(set=3,binding=0,std140) uniform Params {
    vec4 flash;      // rgb: colour, a: amount
    vec4 vignette;   // rgb: colour, a: intensity
    vec4 shape;      // x: vignette radius, y: vignette end (radius + softness), z: bloom intensity, w: grade strength
    vec4 grade;      // x: LUT size N (the strip is N * N wide, N high), y: 1 = nearest cell (palette snap), z: dither amplitude before a nearest lookup, w: 1 = the world is RGBA16F (scrub, highp path)
    highp vec4 look; // x: exposure (linear scale, 1 = neutral), y: tonemap (0 none, 1 PBR Neutral, 2 AgX, 3 AgX punchy, 4 Neutral 2D), z: posterize steps (levels - 1, 0 off), w: dither strength 0 to 1
    highp vec4 fx;   // x: grain strength, y: grain seed (frame index), zw: dither origin in pixels
};

// Trilinear lookup in an N x N x N cube laid out as N slices side by side (x: slice * N + red, y: green, slice: blue).
vec3 gradeColor(vec3 c) {
    highp float n = grade.x;
    highp vec3 p = clamp(c, 0.0, 1.0) * (n - 1.0);
    highp vec2 inv = vec2(1.0 / (n * n), 1.0 / n);
    if (grade.y > 0.5) {
        p = floor(p + 0.5);
        return texture(lut, vec2((p.b * n + p.r + 0.5) * inv.x, (p.g + 0.5) * inv.y)).rgb;
    }
    highp float slice = min(floor(p.b), n - 2.0);
    highp float t = p.b - slice;
    highp float y = (p.g + 0.5) * inv.y;
    highp float x0 = (slice * n + p.r + 0.5) * inv.x;
    highp float x1 = x0 + n * inv.x;
    return mix(texture(lut, vec2(x0, y)).rgb, texture(lut, vec2(x1, y)).rgb, t);
}

// The 8 x 8 Bayer matrix, from M(2n)[y][x] = 4 M(n)[y mod n][x mod n] + M(2)[y div n][x div n] with M(2) = [[0, 2], [3, 1]]:
// the value is 32 (x0 ^ y0) + 16 y0 + 8 (x1 ^ y1) + 4 y1 + 2 (x2 ^ y2) + y2. A threshold in (0, 1).
highp float bayer8(highp ivec2 p) {
    highp int x = p.x & 7;
    highp int y = p.y & 7;
    highp int b = x ^ y;
    highp int v = ((b & 1) << 5) | ((y & 1) << 4) | ((b & 2) << 2) | ((y & 2) << 1) | ((b & 4) >> 1) | ((y & 4) >> 2);
    return (float(v) + 0.5) / 64.0;
}

// lowbias32 (Chris Wellons, public domain), keyed by the pixel and the frame: a uniform value in [0, 1).
highp float hash01(highp uvec2 p, highp uint seed) {
    highp uint h = p.x * 1597334677u ^ p.y * 3812015801u ^ seed * 2654435761u;
    h ^= h >> 16;
    h *= 0x7feb352du;
    h ^= h >> 15;
    h *= 0x846ca68bu;
    h ^= h >> 16;
    return float(h >> 8) * (1.0 / 16777216.0);
}

highp vec3 toLinear(highp vec3 c) { return pow(max(c, vec3(0.0)), vec3(2.2)); }
highp vec3 toDisplay(highp vec3 c) { return pow(max(c, vec3(0.0)), vec3(1.0 / 2.2)); }

// `toe` is Khronos' offset of the darkest channel (x - 6.25 x^2 below 0.08, 0.04 above); Neutral 2D leaves it out, and its
// shoulder then starts at 0.76 directly.
highp vec3 pbrNeutral(highp vec3 c, bool toe) {
    const highp float start = 0.8 - 0.04;
    const highp float desaturation = 0.15;
    highp float x = min(c.r, min(c.g, c.b));
    highp float offset = toe ? (x < 0.08 ? x - 6.25 * x * x : 0.04) : 0.0;
    c -= offset;
    highp float peak = max(c.r, max(c.g, c.b));
    if (peak < start) return c;
    const highp float d = 1.0 - start;
    highp float newPeak = 1.0 - d * d / (peak + d - start);
    c *= newPeak / peak;
    highp float g = 1.0 - 1.0 / (desaturation * (peak - newPeak) + 1.0);
    return mix(c, vec3(newPeak), g);
}

// Row-major matrices written as column vectors: `v * M` is the matrix-vector product.
const mat3 agxInset = mat3(
    vec3(0.842479062, 0.078433600, 0.079223745),
    vec3(0.042328242, 0.878468636, 0.079166127),
    vec3(0.042375655, 0.078433600, 0.879142974));
const mat3 agxOutset = mat3(
    vec3(1.196879005, -0.098020881, -0.099029744),
    vec3(-0.052896852, 1.151903130, -0.098961177),
    vec3(-0.052971636, -0.098043450, 1.151073673));

// Two power segments meeting at the pivot (x0, 0.5) with equal slope: a toe below, a shoulder above.
highp vec3 agxCurve(highp vec3 x) {
    const highp float x0 = 0.606060606;   // log2(0.18) = -2.474 stops in the -12.47 .. 4.03 range
    const highp float a = 2.06;
    const highp float b = 1.34;
    highp vec3 lo = 0.5 * pow(x / x0, vec3(a));
    highp vec3 hi = 1.0 - 0.5 * pow((1.0 - x) / (1.0 - x0), vec3(b));
    return mix(lo, hi, step(vec3(x0), x));
}

highp vec3 agx(highp vec3 c, bool punchy) {
    c = c * agxInset;
    c = clamp((log2(max(c, vec3(1e-10))) + 12.47393) / 16.500, 0.0, 1.0);
    c = agxCurve(c);
    if (punchy) {
        c = pow(c, vec3(1.35));
        highp float luma = dot(c, vec3(0.2126, 0.7152, 0.0722));
        c = vec3(luma) + 1.4 * (c - vec3(luma));
    }
    return clamp(c * agxOutset, 0.0, 1.0);
}

highp float scrub1(highp float x, highp float hi) {
    // Bit patterns, not isnan(): Metal compiles with fast-math, which may assume no NaN and fold isnan() away.
    highp uint u = floatBitsToUint(x);
    highp uint b = u & 0x7fffffffu;
    if (b > 0x7f800000u) return 0.0;                       // NaN
    if (b == 0x7f800000u) return (u >> 31) != 0u ? 0.0 : hi; // -Inf, +Inf
    return clamp(x, 0.0, hi);
}

highp vec3 scrub(highp vec3 c) {
    return vec3(scrub1(c.r, 65000.0), scrub1(c.g, 65000.0), scrub1(c.b, 65000.0));
}

void main() {
    vec3 c;
    if (grade.w < 0.5 && look.y < 0.5 && look.x == 1.0) {
        // The legacy chain on an RGBA8 world, in the shader's own (mediump) precision exactly as before HDR existed, so
        // existing 2D frames keep their bytes: no scrub (an 8-bit target holds no NaN or Inf), no exposure, no tonemap.
        c = texture(world, uv).rgb;
        if (shape.z > 0.0) c += texture(bloom, uv).rgb * shape.z;
    } else {
        highp vec3 hc = scrub(texture(world, uv).rgb);
        if (shape.z > 0.0) hc += scrub(texture(bloom, uv).rgb) * shape.z;
        if (look.x != 1.0) hc = min(hc * look.x, vec3(65000.0));
        // Neutral 2D is the identity below its shoulder (0.76 in linear light, 0.8827 as an encoded value), so a pixel whose brightest
        // channel is under 0.88 skips the gamma round trip (six pow calls) and keeps its value: most of a sprite scene.
        if (look.y > 0.5 && !(look.y > 3.5 && max(hc.r, max(hc.g, hc.b)) < 0.88)) {
            highp vec3 lin = toLinear(hc);
            if (look.y < 1.5) hc = toDisplay(pbrNeutral(lin, true));
            else if (look.y < 3.5) hc = agx(lin, look.y > 2.5);
            else hc = toDisplay(pbrNeutral(lin, false));
        }
        c = min(hc, vec3(60000.0));
    }
    highp ivec2 pix = ivec2(gl_FragCoord.xy);
    if (shape.w > 0.0) {
        vec3 g = c;
        if (grade.y > 0.5 && grade.z > 0.0) g += (bayer8(pix + ivec2(fx.zw)) - 0.5) * grade.z / (grade.x - 1.0);
        c = mix(c, gradeColor(g), shape.w);
    }
    if (vignette.a > 0.0) {
        // 0 at the centre, 1 in the corners, so the shape follows the screen's aspect.
        highp float d = length(uv - vec2(0.5)) * 1.41421356;
        c = mix(c, vignette.rgb, smoothstep(shape.x, shape.y, d) * vignette.a);
    }
    if (flash.a > 0.0) c = mix(c, flash.rgb, flash.a);
    if (fx.x > 0.0) c += (hash01(uvec2(pix), uint(fx.y)) - 0.5) * fx.x;
    if (look.z > 0.0) {
        float t = look.w > 0.0 ? mix(0.5, bayer8(pix + ivec2(fx.zw)), look.w) : 0.5;
        c = floor(clamp(c, 0.0, 1.0) * look.z + t) / look.z;
    }
    pixel = vec4(clamp(c, 0.0, 1.0), 1.0);
}
