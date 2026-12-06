#version 450
#extension GL_GOOGLE_include_directive : require
#include "outline.glsl"
// VAT outline and silhouette vertex stage (docs/3d.md "Outline and see-through silhouette"): pbr-vat.vert's two-clip fetch from the
// atlas and the record of outline.vert, with the animation words of pbr-vat.vert (16 to 22). The outline width is float 23 without its
// sign bit, which is still the wading flag. The flash bits are not used here.
layout(location=0) in vec3 a_position;
layout(location=1) in vec4 a_normal;
layout(location=0) flat out mediump vec4 v_color;
layout(location=1) out vec3 v_world;
#ifdef CLIP
out gl_PerVertex {
    vec4 gl_Position;
    float gl_ClipDistance[1];
};
#endif
layout(set=0,binding=0,std430) readonly buffer Instances { uvec4 inst[]; };
layout(set=0,binding=1,std430) readonly buffer Atlas { uvec2 texel[]; };
layout(set=1,binding=0,std140) uniform Scene {
    mat4 view_proj;
    uvec4 draw;      // x: first instance, y: the wading level, z: vertices per frame, w: this primitive's first vertex in a frame
    vec4 bound_min;  // xyz: the quantisation box, w: 1 for a flat primitive (the normal is the bind pose's)
    vec4 bound_size;
    vec4 pixel;
};

vec3 oct_decode(uint v) {
    vec2 p = vec2(float(v & 255u), float(v >> 8u)) * (2.0 / 255.0) - 1.0;
    vec3 n = vec3(p, 1.0 - abs(p.x) - abs(p.y));
    if (n.z < 0.0) n.xy = (1.0 - abs(n.yx)) * vec2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
    return normalize(n);
}

void fetch(uint frame, uint vertex, out vec3 pos, out vec3 nrm) {
    uvec2 t = texel[frame * draw.z + vertex];
    uvec3 q = uvec3(t.x & 65535u, t.x >> 16u, t.y & 65535u);
    pos = bound_min.xyz + vec3(q) * (1.0 / 65535.0) * bound_size.xyz;
    nrm = bound_min.w > 0.5 ? a_normal.xyz : oct_decode(t.y >> 16u);
}

void sample_clip(uint f0, uint f1, float frac, uint vertex, out vec3 pos, out vec3 nrm) {
    vec3 p0, n0, p1, n1;
    fetch(f0, vertex, p0, n0);
    fetch(f1, vertex, p1, n1);
    pos = mix(p0, p1, frac);
    nrm = mix(n0, n1, frac);
}

void main() {
    uint at = (draw.x + uint(gl_InstanceIndex)) * 6u;
    uvec4 w0 = inst[at];
    uvec4 w1 = inst[at + 1u];
    uvec4 w2 = inst[at + 2u];
    uvec4 w3 = inst[at + 3u];
    uvec4 w4 = inst[at + 4u];
    uvec4 w5 = inst[at + 5u];
    vec3 c0 = uintBitsToFloat(w0.xyz);
    vec3 c1 = uintBitsToFloat(uvec3(w0.w, w1.xy));
    vec3 c2 = uintBitsToFloat(uvec3(w1.zw, w2.x));
    vec3 t = uintBitsToFloat(w2.yzw);
    uint vertex = draw.w + uint(gl_VertexIndex);
    vec3 pos, nrm;
    sample_clip(w4.x & 0xfffffu, w4.y & 0xfffffu, uintBitsToFloat(w4.z), vertex, pos, nrm);
    float blend = uintBitsToFloat(w5.z);
    if (blend > 0.0) {
        vec3 pos2, nrm2;
        sample_clip(uint(uintBitsToFloat(w4.w)), uint(uintBitsToFloat(w5.x)), uintBitsToFloat(w5.y), vertex, pos2, nrm2);
        pos = mix(pos, pos2, blend);
        nrm = mix(nrm, nrm2, blend);
    }
    vec3 world = mat3(c0, c1, c2) * pos + t;
    vec3 n0 = cross(c1, c2);
    float flip = dot(c0, n0) < 0.0 ? -1.0 : 1.0;
    vec3 normal = mat3(n0, cross(c2, c0), cross(c0, c1)) * flip * nrm;
    v_color = uintBitsToFloat(w3);
    v_world = world;
    gl_Position = outlineClip(view_proj, world, normal, uintBitsToFloat(w5.w & 0x7fffffffu), pixel);
#ifdef CLIP
    bool wade = (w5.w & 0x80000000u) != 0u;
    gl_ClipDistance[0] = wade ? world.y - uintBitsToFloat(draw.y) : 1.0;
#endif
}
