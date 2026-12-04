#version 450
// The ambient occlusion's upsample (docs/3d.md "Ambient occlusion"): the full-size texture the lit shaders read, from the denoised
// occlusion texels. A texel (i, j) holds the occlusion of the full-resolution pixel (scale * i, scale * j) and that pixel's view depth
// (ao-blur.frag), so the pixel takes the 2 x 2 texels around it with bilinear weights times how close their depth is to its own depth:
// the occlusion of one side of a silhouette does not reach the other. At full resolution (scale 1) it is a copy.
layout(location=0) in vec2 uv;
layout(location=0) out vec4 out_ao;
layout(set=2,binding=0) uniform sampler2D t_ao;
layout(set=2,binding=1) uniform sampler2D t_depth;
layout(set=3,binding=0,std140) uniform Params {
    vec4 setup;     // x: full-resolution pixels per occlusion texel (1 or 2), z: depth tolerance in world units, w: and per unit of depth
    vec4 clip_map;  // a, b, c, e: clip z = a * d + b and clip w = c * d + e for a view depth d
};

float linearDepth(float z) {
    return (clip_map.y - z * clip_map.w) / (z * clip_map.z - clip_map.x);
}

void main() {
    int scale = int(setup.x + 0.5);
    ivec2 frag = ivec2(gl_FragCoord.xy);
    float zc = texelFetch(t_depth, frag, 0).r;
    if (zc <= 0.0) {
        out_ao = vec4(1.0);
        return;
    }
    float dc = linearDepth(zc);
    float inv_tol = 1.0 / (setup.z + setup.w * dc);
    ivec2 t0 = frag / scale;
    ivec2 last = textureSize(t_ao, 0) - 1;
    vec2 f = (vec2(frag) - vec2(t0 * scale)) / float(scale);
    float sum = 0.0;
    float weight = 0.0;
    for (int m = 0; m < 2; ++m) {
        float wy = m == 0 ? 1.0 - f.y : f.y;
        if (wy <= 0.0) continue;
        for (int c = 0; c < 2; ++c) {
            float wx = c == 0 ? 1.0 - f.x : f.x;
            if (wx <= 0.0) continue;
            vec2 t = texelFetch(t_ao, min(t0 + ivec2(c, m), last), 0).rg;
            if (t.y < -1e29) continue;
            float dd = (t.y - dc) * inv_tol;
            float w = wx * wy * exp(-dd * dd);
            sum += t.x * w;
            weight += w;
        }
    }
    // A pixel no tap agrees with (a thin sliver far from its neighbours in depth) keeps the nearest texel's own value.
    out_ao = vec4(weight > 1e-4 ? sum / weight : texelFetch(t_ao, min(t0 + ivec2(f.x >= 0.5 ? 1 : 0, f.y >= 0.5 ? 1 : 0), last), 0).r);
}
