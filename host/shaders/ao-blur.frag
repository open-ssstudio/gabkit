#version 450
// The ambient occlusion's denoise (docs/3d.md "Ambient occlusion"): one axis of a 7-tap bilateral blur. Taps are weighted by a
// gaussian and by how close their view depth is to the centre's, so occlusion does not leak across an edge. The vertical pass writes
// the full-resolution texture the lit shaders read, so at half resolution it is also the depth-aware upsample: each output pixel
// weighs the half-resolution texels around it by the full-resolution depth at their centres.
layout(location=0) in vec2 uv;
layout(location=0) out vec4 out_ao;
layout(set=2,binding=0) uniform sampler2D t_ao;
layout(set=2,binding=1) uniform sampler2D t_depth;
layout(set=3,binding=0,std140) uniform Params {
    vec4 step_uv;   // xy: one source texel along the blur axis in uv, z: depth tolerance in world units, w: and per unit of depth
    vec4 clip_map;  // a, b, c, e: clip z = a * d + b and clip w = c * d + e for a view depth d
};

float linearDepth(float z) {
    return (clip_map.y - z * clip_map.w) / (z * clip_map.z - clip_map.x);
}

float depthAt(vec2 at) {
    ivec2 size = textureSize(t_depth, 0);
    ivec2 p = clamp(ivec2(at * vec2(size)), ivec2(0), size - 1);
    return texelFetch(t_depth, p, 0).r;
}

void main() {
    float zc = depthAt(uv);
    if (zc <= 0.0) {
        out_ao = vec4(1.0);
        return;
    }
    float dc = linearDepth(zc);
    float sum = texture(t_ao, uv).r;
    float weight = 1.0;
    for (int k = -3; k <= 3; ++k) {
        if (k == 0) continue;
        vec2 at = uv + step_uv.xy * float(k);
        float z = depthAt(at);
        if (z <= 0.0) continue;
        float dd = (linearDepth(z) - dc) / (step_uv.z + step_uv.w * dc);
        float w = exp(-0.18 * float(k * k)) * exp(-dd * dd);
        sum += texture(t_ao, at).r * w;
        weight += w;
    }
    out_ao = vec4(sum / weight);
}
