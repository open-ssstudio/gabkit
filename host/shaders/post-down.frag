#version 310 es
// Bloom downsample, dual filter: the centre tap counts four times and the four corners once, each a bilinear fetch,
// so one pass halves the size with a 4 x 4 footprint in five taps. PREFILTER (the first pass, from the world target)
// applies the soft threshold to every tap before averaging. (A lone hot pixel can still shimmer as it moves; a
// luma-weighted average would damp that and is not done.)
// Colour maths is mediump, coordinates stay highp.
precision mediump float;
precision highp sampler2D;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D source;
layout(set=3,binding=0,std140) uniform Params {
    vec4 texel;      // xy: one source texel in uv, zw unused
    vec4 threshold;  // x: threshold, y: knee (both 0 to 1 of the brightest channel), zw unused
};

#ifdef PREFILTER
#ifdef HDR
// The HDR variant (post-down-first-hdr.frag, for an RGBA16F world): the taps are scrubbed, NaN becomes 0 and values clamp to
// 4096 (bloom of anything brighter is the same white), so one bad pixel cannot turn into an Inf that the additive up chain
// smears into a black square, and the up chain's sums stay below the RGBA16F maximum. A separate variant, so the RGBA8
// shader (every 2D game) keeps its exact code and bytes.
highp float scrub1(highp float x, highp float hi) {
    // Bit patterns, not isnan(): Metal compiles with fast-math, which may assume no NaN and fold isnan() away.
    highp uint u = floatBitsToUint(x);
    highp uint b = u & 0x7fffffffu;
    if (b > 0x7f800000u) return 0.0;                       // NaN
    if (b == 0x7f800000u) return (u >> 31) != 0u ? 0.0 : hi; // -Inf, +Inf
    return clamp(x, 0.0, hi);
}

highp vec3 scrub(highp vec3 c) {
    return vec3(scrub1(c.r, 4096.0), scrub1(c.g, 4096.0), scrub1(c.b, 4096.0));
}
#endif

vec3 bright(vec3 c) {
    float peak = max(c.r, max(c.g, c.b));
    float soft = clamp(peak - threshold.x + threshold.y, 0.0, 2.0 * threshold.y);
    soft = soft * soft / (4.0 * threshold.y + 0.0001);
    return c * (max(soft, peak - threshold.x) / max(peak, 0.0001));
}
#ifdef HDR
#define TAP(offset) bright(scrub(texture(source, uv + (offset)).rgb))
#else
#define TAP(offset) bright(texture(source, uv + (offset)).rgb)
#endif
#else
#define TAP(offset) texture(source, uv + (offset)).rgb
#endif

void main() {
    highp vec2 h = texel.xy;
    vec3 sum = TAP(vec2(0.0)) * 4.0;
    sum += TAP(vec2(-h.x, -h.y));
    sum += TAP(vec2(h.x, -h.y));
    sum += TAP(vec2(-h.x, h.y));
    sum += TAP(vec2(h.x, h.y));
    pixel = vec4(sum * 0.125, 1.0);
}
