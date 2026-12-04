#version 450
// Depth of field with a half-size gather (docs/3d.md "Depth of field"): the same signed circle of confusion per pixel as the full-size gather, but the
// blur runs on a half-size picture and is mixed back over the sharp one. Three passes of this one source, picked by a define (the full-size shader, dof.frag, has the model's notes):
//   DOF_DOWN    (half size) every texel averages its 2 x 2 full-size pixels, weighted toward the blurrier ones so a sharp foreground edge does
//               not tint the blur behind it, and keeps their mean radius (in half-size pixels) in alpha;
//   DOF_GATHER  (half size) the golden-angle gather of the full-size shader over those texels: a tap counts when its own radius reaches the
//               pixel (the depth is not needed: see below), one read a tap;
//   (neither)   (full size) a pixel with a radius under half a pixel is copied; the others take the blurred texels around them (bilinear, with a
//               weight that prefers texels of a similar radius, so the blur does not run in from a sharp neighbour), mixed with the sharp pixel
//               over the first pixel of radius.
// `reach` is a tap's own radius whatever the depth order, because a tap's distance is under the pixel's radius (the full-size shader's note).
layout(location=0) out vec4 out_color;
#if defined(DOF_GATHER)
layout(set=2,binding=0) uniform sampler2D t_half;
#else
layout(set=2,binding=0) uniform sampler2D t_color;
layout(set=2,binding=1) uniform sampler2D t_depth;
#if !defined(DOF_DOWN)
layout(set=2,binding=2) uniform sampler2D t_half;
#endif
#endif
layout(set=3,binding=0,std140) uniform Params {
    vec4 plane_num;
    vec4 plane_den;
    vec4 clip_map;
    vec4 box;
    vec4 mode;
    vec4 a;
    vec4 b;
    vec4 view;
};

float noise2(vec2 p) {
    return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));
}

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

#if !defined(DOF_GATHER)
float radiusAt(ivec2 p) {
    bool band = mode.x > 0.5 && mode.x < 1.5;
    return abs(cocAt(p, band ? 0.0 : texelFetch(t_depth, p, 0).r));
}
#endif

void main() {
    ivec2 lo = ivec2(floor(box.xy));
    ivec2 hi = ivec2(ceil(box.xy + box.zw)) - 1;
    ivec2 p = ivec2(gl_FragCoord.xy);
#if defined(DOF_DOWN)
    vec3 sum = vec3(0.0);
    float rsum = 0.0;
    float total = 0.0;
    for (int k = 0; k < 4; k++) {
        ivec2 q = clamp(p * 2 + ivec2(k & 1, k >> 1), lo, hi);
        float r = radiusAt(q);
        float w = r + 0.25;
        sum += texelFetch(t_color, q, 0).rgb * w;
        rsum += r * w;
        total += w;
    }
    out_color = vec4(sum / total, 0.5 * rsum / total);
#elif defined(DOF_GATHER)
    ivec2 hlo = lo >> 1;
    ivec2 hhi = hi >> 1;
    vec4 t0 = texelFetch(t_half, p, 0);
    float r0 = t0.a;
    if (r0 < 0.5 || any(lessThan(p, hlo)) || any(greaterThan(p, hhi))) {
        out_color = t0;
        return;
    }
    vec3 sum = t0.rgb;
    float total = 1.0;
    float taps = mode.z;
    float turn = noise2(vec2(p)) * 6.2831853;
    vec2 dir = vec2(cos(turn), sin(turn));
    const vec2 golden = vec2(-0.7373688782616119, 0.675490294061441);
    float area = r0 * r0 / taps;
    for (float i = 0.0; i < taps; i += 1.0) {
        float r = sqrt((i + 0.5) * area);
        ivec2 q = clamp(p + ivec2(floor(dir * r + 0.5)), hlo, hhi);
        dir = vec2(dir.x * golden.x - dir.y * golden.y, dir.x * golden.y + dir.y * golden.x);
        vec4 t = q == p ? t0 : texelFetch(t_half, q, 0);
        float w = clamp(t.a - r + 1.0, 0.0, 1.0) * step(0.5, t.a);
        sum += t.rgb * w;
        total += w;
    }
    out_color = vec4(sum / total, r0);
#else
    vec4 c0 = texelFetch(t_color, p, 0);
    if (any(lessThan(p, lo)) || any(greaterThan(p, hi))) {
        out_color = c0;
        return;
    }
    float r0 = radiusAt(p);
    if (r0 < 0.5) {
        out_color = c0;
        return;
    }
    ivec2 hlo = lo >> 1;
    ivec2 hhi = hi >> 1;
    vec2 u = (vec2(p) + 0.5) * 0.5 - 0.5;
    ivec2 base = ivec2(floor(u));
    vec2 f = u - vec2(base);
    vec3 sum = vec3(0.0);
    float total = 0.0;
    float tol = max(1.0, 0.5 * r0);
    for (int k = 0; k < 4; k++) {
        ivec2 o = ivec2(k & 1, k >> 1);
        vec4 t = texelFetch(t_half, clamp(base + o, hlo, hhi), 0);
        float wb = (o.x == 1 ? f.x : 1.0 - f.x) * (o.y == 1 ? f.y : 1.0 - f.y);
        float w = wb * (clamp(1.0 - abs(2.0 * t.a - r0) / tol, 0.0, 1.0) + 0.001);
        sum += t.rgb * w;
        total += w;
    }
    out_color = vec4(mix(c0.rgb, sum / total, clamp(r0 - 0.5, 0.0, 1.0)), c0.a);
#endif
}
