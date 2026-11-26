#version 450
// The ambient occlusion's denoise and upsample (docs/3d.md "Ambient occlusion"). A texel (i, j) of the occlusion texture holds the
// occlusion of the full-resolution pixel (scale * i, scale * j) (scale is 1 at full resolution, 2 at half), so every tap is read with
// texelFetch and weighted by how close the depth at the pixel it stands for is to the depth at the pixel being written. Mode 0 blurs
// along x at the occlusion's size (7 taps, a gaussian times that depth weight). Mode 1 writes the full-size texture the lit shaders
// read: a bilateral upsample in x (the two texel columns around the pixel, linear weights) and a blur in y (eight rows, a gaussian of
// the distance in texels), all weighted by depth, so occlusion does not cross a silhouette in either axis.
layout(location=0) in vec2 uv;
layout(location=0) out vec4 out_ao;
layout(set=2,binding=0) uniform sampler2D t_ao;
layout(set=2,binding=1) uniform sampler2D t_depth;
layout(set=3,binding=0,std140) uniform Params {
    vec4 setup;     // x: full-resolution pixels per occlusion texel (1 or 2), y: mode (0 blur x, 1 blur y and upsample), z: depth tolerance in world units, w: and per unit of depth
    vec4 clip_map;  // a, b, c, e: clip z = a * d + b and clip w = c * d + e for a view depth d
};

float linearDepth(float z) {
    return (clip_map.y - z * clip_map.w) / (z * clip_map.z - clip_map.x);
}

float depthAtPixel(ivec2 p) {
    return texelFetch(t_depth, clamp(p, ivec2(0), textureSize(t_depth, 0) - 1), 0).r;
}

float aoAt(ivec2 t) {
    return texelFetch(t_ao, clamp(t, ivec2(0), textureSize(t_ao, 0) - 1), 0).r;
}

float depthWeight(float z, float dc) {
    float dd = (linearDepth(z) - dc) / (setup.z + setup.w * dc);
    return exp(-dd * dd);
}

void main() {
    int scale = int(setup.x + 0.5);
    ivec2 frag = ivec2(gl_FragCoord.xy);
    if (setup.y < 0.5) {
        ivec2 src = frag * scale;
        float zc = depthAtPixel(src);
        if (zc <= 0.0) {
            out_ao = vec4(1.0);
            return;
        }
        float dc = linearDepth(zc);
        float sum = aoAt(frag);
        float weight = 1.0;
        for (int k = -3; k <= 3; ++k) {
            if (k == 0) continue;
            float z = depthAtPixel((frag + ivec2(k, 0)) * scale);
            if (z <= 0.0) continue;
            float w = exp(-0.18 * float(k * k)) * depthWeight(z, dc);
            sum += aoAt(frag + ivec2(k, 0)) * w;
            weight += w;
        }
        out_ao = vec4(sum / weight);
        return;
    }
    float zc = depthAtPixel(frag);
    if (zc <= 0.0) {
        out_ao = vec4(1.0);
        return;
    }
    float dc = linearDepth(zc);
    ivec2 t0 = frag / scale;
    vec2 f = (vec2(frag) - vec2(t0 * scale)) / float(scale);
    float sum = 0.0;
    float weight = 0.0;
    // Rows -3..3 around the pixel's own (an upper texel row only when the pixel sits between two), so the kernel is symmetric.
    for (int m = -3; m <= (f.y > 0.0 ? 4 : 3); ++m) {
        float dy = float(m) - f.y;
        float wy = exp(-0.18 * dy * dy);
        for (int c = 0; c < 2; ++c) {
            float wx = c == 0 ? 1.0 - f.x : f.x;
            if (wx <= 0.0) continue;
            ivec2 t = t0 + ivec2(c, m);
            float z = depthAtPixel(t * scale);
            if (z <= 0.0) continue;
            float w = wx * wy * depthWeight(z, dc);
            sum += aoAt(t) * w;
            weight += w;
        }
    }
    // A pixel no tap agrees with (a thin sliver far from its neighbours in depth) keeps the nearest texel's own value.
    out_ao = vec4(weight > 1e-4 ? sum / weight : aoAt(t0 + ivec2(f.x >= 0.5 ? 1 : 0, f.y >= 0.5 ? 1 : 0)));
}
