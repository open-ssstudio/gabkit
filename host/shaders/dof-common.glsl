// Shared by the depth of field's shaders (dof.frag, dof-low.frag, dof-mid.frag; docs/3d.md "Depth of field"): the uniform block, the circle of
// confusion of a pixel, and the scrub of a colour read.
layout(set=3,binding=0,std140) uniform Params {
    vec4 plane_num;      // plane: the signed distance is dot(plane_num, v) / dot(plane_den, v) for v = (pixel x, pixel y, stored depth, 1)
    vec4 plane_den;
    vec4 clip_map;       // a, b, c, e: clip z = a * d + b and clip w = c * d + e for a view depth d
    vec4 box;            // the viewport in target pixels: xy origin, zw size
    vec4 mode;           // x: 0 lens, 1 band, 2 plane; y: the largest radius in pixels; z: taps of a gather; w: 1 for near_spread
    vec4 a;              // lens: x focus distance, y radius pixels per unit of (1 / focus - 1 / depth); band: x focus, y half width, z falloff (fractions of the viewport height); w: the level (0 low, 1 medium, 2 high)
    vec4 b;              // plane: x half width, y falloff (world units); zw: the direction of a blur pass in texels (dof-low.frag)
    vec4 view;           // the scene's whole viewport in target pixels (xy origin, zw size; box is its clipped part): the band's fractions are of it
};

// The signed radius in pixels of the circle of confusion of pixel `p` with stored depth `z`.
float cocAt(ivec2 p, float z) {
    float m = mode.x;
    if (m < 0.5) {
        if (z <= 0.0) return mode.y;
        // 1 / depth straight from the clip map (the inverse of the view depth: clip z = a * d + b and clip w = c * d + e), with the depth kept
        // at 1e-4 or more as before. With reversed-Z, n is positive, so the clamp on the denominator is the clamp on the depth.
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

// A colour read from the world target with NaN made 0 and Inf and the rest clamped to the RGBA16F range, so one bad pixel cannot spread over the
// half-size blur of its neighbourhood (the bloom's prefilter does the same).
float scrub1(float x) {
    // Bit patterns, not isnan(): Metal compiles with fast-math, which may assume no NaN and fold isnan() away.
    uint u = floatBitsToUint(x);
    uint m = u & 0x7fffffffu;
    if (m > 0x7f800000u) return 0.0;                         // NaN
    if (m == 0x7f800000u) return (u >> 31) != 0u ? 0.0 : 65000.0; // -Inf, +Inf
    return clamp(x, 0.0, 65000.0);
}

vec3 scrub(vec3 c) {
    return vec3(scrub1(c.r), scrub1(c.g), scrub1(c.b));
}
