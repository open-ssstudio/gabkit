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
vec3 bright(vec3 c) {
    float peak = max(c.r, max(c.g, c.b));
    float soft = clamp(peak - threshold.x + threshold.y, 0.0, 2.0 * threshold.y);
    soft = soft * soft / (4.0 * threshold.y + 0.0001);
    return c * (max(soft, peak - threshold.x) / max(peak, 0.0001));
}
#define TAP(offset) bright(texture(source, uv + (offset)).rgb)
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
