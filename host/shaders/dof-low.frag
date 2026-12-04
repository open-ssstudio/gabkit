#version 450
#extension GL_GOOGLE_include_directive : require
// Depth of field as a basic image effect (docs/3d.md "Depth of field"), the Gaussian mode of Unity URP: one blurred copy of the picture at half size,
// mixed with the sharp picture by each pixel's circle of confusion. No gather. Four passes of this one source, picked by a define:
//   DOF_DOWN    (half size) 2 x 2 pixels to one texel, each pixel weighted by how much it blurs (`amountAt`), the colour
//               premultiplied by that weight and the weight kept in alpha, so a sharp pixel adds nothing to the blur around it;
//   DOF_BLUR    (half size) a 9 tap Gaussian along `b.zw` (the horizontal pass, then the vertical one), sigma half the largest radius, on the
//               premultiplied colour and the weight alike;
//   (neither)   (full size) a pixel with a radius under half a pixel is copied; the others mix the sharp pixel with the blurred colour
//               (colour over weight, read bilinearly) by the same weight.
// HDR: the weights are at most 1 and the kernel sums to 1, so a blurred value never exceeds the largest source value.
layout(location=0) out vec4 out_color;
#if defined(DOF_BLUR)
layout(set=2,binding=0) uniform sampler2D t_src;
#else
layout(set=2,binding=0) uniform sampler2D t_color;
layout(set=2,binding=1) uniform sampler2D t_depth;
#if !defined(DOF_DOWN)
layout(set=2,binding=2) uniform sampler2D t_half;
#endif
#endif
#include "dof-common.glsl"

#if !defined(DOF_BLUR)
// How much pixel `p` is blurred: 0 under half a pixel of radius, 1 from half the largest radius on (the one blurred copy has the full radius, and a
// slower ramp would show the sharp picture through the blur of a pixel at a middle radius).
float amountAt(ivec2 p) {
    bool band = mode.x > 0.5 && mode.x < 1.5;
    float r = abs(cocAt(p, band ? 0.0 : texelFetch(t_depth, p, 0).r));
    return clamp(2.0 * (r - 0.5) / max(mode.y - 0.5, 1e-4), 0.0, 1.0);
}
#endif

void main() {
    ivec2 lo = ivec2(floor(box.xy));
    ivec2 hi = ivec2(ceil(box.xy + box.zw)) - 1;
    ivec2 p = ivec2(gl_FragCoord.xy);
#if defined(DOF_DOWN)
    vec4 sum = vec4(0.0);
    for (int k = 0; k < 4; k++) {
        ivec2 q = clamp(p * 2 + ivec2(k & 1, k >> 1), lo, hi);
        float w = amountAt(q);
        sum += vec4(scrub(texelFetch(t_color, q, 0).rgb) * w, w);
    }
    out_color = sum * 0.25;
#elif defined(DOF_BLUR)
    ivec2 hlo = lo >> 1;
    ivec2 hhi = hi >> 1;
    vec2 size = vec2(textureSize(t_src, 0));
    // Sigma in half-size texels; the taps spread wider than a texel once sigma passes 2.5 (the bilinear read averages the gaps).
    float sigma = max(0.25 * mode.y, 0.5);
    float step_len = max(1.0, 0.6 * sigma);
    vec4 sum = vec4(0.0);
    float total = 0.0;
    for (int i = -4; i <= 4; i++) {
        float o = float(i) * step_len;
        vec2 q = clamp(vec2(p) + o * b.zw, vec2(hlo), vec2(hhi));
        float w = exp(-0.5 * o * o / (sigma * sigma));
        sum += texture(t_src, (q + 0.5) / size) * w;
        total += w;
    }
    out_color = sum / total;
#else
    vec4 c0 = texelFetch(t_color, p, 0);
    if (any(lessThan(p, lo)) || any(greaterThan(p, hi))) {
        out_color = c0;
        return;
    }
    float w = amountAt(p);
    vec4 t = texture(t_half, (vec2(p) + 0.5) / (2.0 * vec2(textureSize(t_half, 0))));
    // `w` is zero under half a pixel of radius: copied. Elsewhere the blurred colour, falling back to the sharp one where the blur has nothing.
    vec3 blurred = t.a > 1e-5 ? t.rgb / t.a : c0.rgb;
    out_color = vec4(mix(c0.rgb, blurred, w), c0.a);
#endif
}
