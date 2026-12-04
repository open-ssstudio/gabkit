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
    vec2 f = (vec2(frag) - vec2(t0 * scale)) / float(scale);
    // The 2 x 2 texels in two gathers (visibility, view depth), with no branch on the pixel's position in the texel: a group of
    // neighbouring pixels holds all four positions, so a branch would run every case anyway. The sampler clamps to the edge. The
    // components are (t0, t0 + y), (t0 + x, t0 + y), (t0 + x, t0), (t0).
    vec2 corner = (vec2(t0) + 1.0) / vec2(textureSize(t_ao, 0));
    vec4 gv = textureGather(t_ao, corner, 0);
    vec4 gd = textureGather(t_ao, corner, 1);
    // A texel without a surface (-1e30) gets a weight of 0: the distance is clamped to 16 tolerances, so exp(-256) is 0 in a 32-bit
    // float, which is not left to fast math's exp(-inf).
    vec4 dd = clamp((gd - dc) * inv_tol, -16.0, 16.0);
    vec4 w = vec4((1.0 - f.x) * f.y, f.x * f.y, f.x * (1.0 - f.y), (1.0 - f.x) * (1.0 - f.y)) * exp(-dd * dd);
    float weight = w.x + w.y + w.z + w.w;
    // A pixel no tap agrees with (a thin sliver far from its neighbours in depth) keeps the nearest texel's own value.
    float nearest = f.y >= 0.5 ? (f.x >= 0.5 ? gv.y : gv.x) : (f.x >= 0.5 ? gv.z : gv.w);
    out_ao = vec4(weight > 1e-4 ? dot(gv, w) / weight : nearest);
}
