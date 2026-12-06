#version 450
#extension GL_GOOGLE_include_directive : require
#include "outline.glsl"
// Vertex stage of the outline and see-through silhouette passes for static meshes (docs/3d.md "Outline and see-through silhouette"). It
// reads the same 24-float record as pbr.vert, written by `State.fxRecord`: tint is the flat colour, float 16 the outline width in
// logical pixels (0: the silhouette, which draws the mesh where it is), the sign of float 22 the wading flag.
layout(location=0) in vec3 a_position;
layout(location=1) in vec4 a_normal;
layout(location=0) flat out mediump vec4 v_color;
layout(location=1) out vec3 v_world;
#ifdef CLIP
// Wading clip, as pbr-clip.vert.
out gl_PerVertex {
    vec4 gl_Position;
    float gl_ClipDistance[1];
};
#endif
layout(set=1,binding=0,std140) uniform Scene {
    mat4 view_proj;
    uvec4 draw;      // x: first instance, y: the wading level (float bits)
    vec4 pixel;      // see outline.glsl
};
layout(set=0,binding=0,std430) readonly buffer Instances { vec4 inst[]; };

void main() {
    uint at = (draw.x + uint(gl_InstanceIndex)) * 6u;
    vec4 w0 = inst[at];
    vec4 w1 = inst[at + 1u];
    vec4 w2 = inst[at + 2u];
    vec4 w3 = inst[at + 3u];
    vec4 w4 = inst[at + 4u];
    vec4 w5 = inst[at + 5u];
    vec3 c0 = w0.xyz;
    vec3 c1 = vec3(w0.w, w1.xy);
    vec3 c2 = vec3(w1.zw, w2.x);
    vec3 t = w2.yzw;
    vec3 world = mat3(c0, c1, c2) * a_position + t;
    vec3 n0 = cross(c1, c2);
    float flip = dot(c0, n0) < 0.0 ? -1.0 : 1.0;
    vec3 normal = mat3(n0, cross(c2, c0), cross(c0, c1)) * flip * a_normal.xyz;
    v_color = w3;
    v_world = world;
    gl_Position = outlineClip(view_proj, world, normal, w4.x, pixel);
#ifdef CLIP
    bool wade = (floatBitsToUint(w5.z) >> 31u) != 0u;
    gl_ClipDistance[0] = wade ? world.y - uintBitsToFloat(draw.y) : 1.0;
#endif
}
