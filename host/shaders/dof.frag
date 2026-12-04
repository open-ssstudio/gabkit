#version 450
// Depth of field (docs/3d.md "Depth of field"): a gather blur of the HDR world colour by a signed circle of confusion per pixel
// (positive: behind the focus, negative: in front). Each pixel gathers `taps` samples on a golden-angle spiral over its own radius
// (or, with near_spread, the largest radius, so a blurred foreground spreads over a sharp background). A tap counts when its own
// radius reaches the pixel, and a tap behind the pixel is limited to the pixel's radius, so a sharp foreground never bleeds into a blurred
// background and a blurred background never paints over a sharp foreground. Three circle models: a thin lens (perspective), a band of
// screen y and a distance from a world plane (the tilt-shifts). A pixel with a radius under half a pixel is copied unchanged.
layout(location=0) in vec2 uv;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_color;
layout(set=2,binding=1) uniform sampler2D t_depth;
layout(set=3,binding=0,std140) uniform Params {
    vec4 plane_num;      // plane: the signed distance is dot(plane_num, v) / dot(plane_den, v) for v = (pixel x, pixel y, stored depth, 1)
    vec4 plane_den;
    vec4 clip_map;       // a, b, c, e: clip z = a * d + b and clip w = c * d + e for a view depth d
    vec4 box;            // the viewport in target pixels: xy origin, zw size
    vec4 mode;           // x: 0 lens, 1 band, 2 plane; y: the largest radius in pixels; z: taps; w: 1 for near_spread
    vec4 a;              // lens: x focus distance, y radius pixels per unit of (1 / focus - 1 / depth); band: x focus, y half width, z falloff (fractions of the viewport height)
    vec4 b;              // plane: x half width, y falloff (world units)
    vec4 view;           // the scene's whole viewport in target pixels (xy origin, zw size; box is its clipped part): the band's fractions are of it
};

float noise2(vec2 p) {
    return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));
}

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

void main() {
    ivec2 lo = ivec2(floor(box.xy));
    ivec2 hi = ivec2(ceil(box.xy + box.zw)) - 1;
    ivec2 p = ivec2(gl_FragCoord.xy);
    vec4 c0 = texelFetch(t_color, p, 0);
    if (any(lessThan(p, lo)) || any(greaterThan(p, hi))) {
        out_color = c0;
        return;
    }
    float z0 = texelFetch(t_depth, p, 0).r;
    float r0 = abs(cocAt(p, z0));
    float rs = mode.w > 0.5 ? max(r0, mode.y) : r0;
    if (rs < 0.5) {
        out_color = c0;
        return;
    }
    // Depth is reversed-Z (0 is the clear sky), so the pixel a tap reads is behind this one when its stored depth is smaller.
    // The band's radius needs no depth: its taps fetch one only to compare with a larger radius than the pixel's.
    bool band = mode.x > 0.5 && mode.x < 1.5;
    vec3 sum = c0.rgb;
    float total = 1.0;
    float taps = mode.z;
    // The spiral's direction is rotated by the golden angle after each tap instead of taking a cosine and a sine of it.
    float turn = noise2(vec2(p)) * 6.2831853;
    vec2 dir = vec2(cos(turn), sin(turn));
    const vec2 golden = vec2(-0.7373688782616119, 0.675490294061441); // cos and sin of 2.39996323
    float area = rs * rs / taps;
    for (float i = 0.0; i < taps; i += 1.0) {
        float r = sqrt((i + 0.5) * area);
        ivec2 q = clamp(p + ivec2(floor(dir * r + 0.5)), lo, hi);
        dir = vec2(dir.x * golden.x - dir.y * golden.y, dir.x * golden.y + dir.y * golden.x);
        // A tap that lands on the pixel itself has everything already.
        bool moved = q != p;
        float zq = z0;
        float rq = r0;
        if (moved) {
            if (band) {
                rq = abs(cocAt(q, 0.0));
                if (rq > r0) zq = texelFetch(t_depth, q, 0).r;
            } else {
                zq = texelFetch(t_depth, q, 0).r;
                rq = abs(cocAt(q, zq));
            }
        }
        float reach = zq < z0 ? min(rq, r0) : rq;
        float w = clamp(reach - r + 1.0, 0.0, 1.0) * step(0.5, reach);
        if (w > 0.0) {
            sum += (moved ? texelFetch(t_color, q, 0).rgb : c0.rgb) * w;
            total += w;
        }
    }
    out_color = vec4(sum / total, c0.a);
}
