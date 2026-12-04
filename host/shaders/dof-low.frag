#version 450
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
layout(set=3,binding=0,std140) uniform Params {
    vec4 plane_num;      // plane: the signed distance is dot(plane_num, v) / dot(plane_den, v) for v = (pixel x, pixel y, stored depth, 1)
    vec4 plane_den;
    vec4 clip_map;       // a, b, c, e: clip z = a * d + b and clip w = c * d + e for a view depth d
    vec4 box;            // the viewport in target pixels: xy origin, zw size
    vec4 mode;           // x: 0 lens, 1 band, 2 plane; y: the largest radius in pixels; z, w: unused
    vec4 a;              // lens: x focus distance, y radius pixels per unit of (1 / focus - 1 / depth); band: x focus, y half width, z falloff (fractions of the viewport height)
    vec4 b;              // plane: x half width, y falloff (world units); zw: the blur direction in texels
    vec4 view;           // the scene's whole viewport in target pixels (xy origin, zw size; box is its clipped part): the band's fractions are of it
};

// The signed radius in pixels of the circle of confusion of pixel `p` with stored depth `z`.
float cocAt(ivec2 p, float z) {
    float m = mode.x;
    if (m < 0.5) {
        if (z <= 0.0) return mode.y;
        float n = z * clip_map.z - clip_map.x;
        float inv_d = n / max(clip_map.y - z * clip_map.w, n * 1e-4);
        return clamp(a.y * (1.0 / a.x - inv_d), -mode.y, mode.y);
    }
    if (m < 1.5) {
        float y = (float(p.y) + 0.5 - view.y) / view.w;
        float s = (abs(y - a.x) - a.y) / max(a.z, 1e-4);
        float r = mode.y * smoothstep(0.0, 1.0, s);
        return y > a.x ? -r : r;
    }
    vec4 v = vec4(vec2(p), z, 1.0);
    float s = dot(plane_num, v) / dot(plane_den, v);
    float r = mode.y * smoothstep(0.0, 1.0, (abs(s) - b.x) / max(b.y, 1e-4));
    return s > 0.0 ? r : -r;
}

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
        sum += vec4(texelFetch(t_color, q, 0).rgb * w, w);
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
