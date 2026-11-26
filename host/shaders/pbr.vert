#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"
// Metal-rough PBR mesh vertex stage (docs/3d.md "Renderer"). The vertex is the GKMS 40-byte vertex; the per-instance
// record is 24 floats in a storage buffer: world matrix (three columns, then the translation), tint, metallic and
// roughness overrides (negative: use the material), additive emissive, and in floats 22 and 23 the colour flash (12 bits each of r, g, b and
// the amount, as integers; see Instance.flash).
layout(location=0) in vec3 a_position;
layout(location=1) in vec4 a_normal;
layout(location=2) in vec4 a_tangent;
layout(location=3) in vec2 a_uv;
layout(location=4) in vec4 a_color;
layout(location=0) out vec3 v_world;
layout(location=1) out vec3 v_normal;
layout(location=2) out vec4 v_tangent;
layout(location=3) out vec2 v_uv;
layout(location=4) out vec4 v_color;
layout(location=5) flat out vec2 v_override;
layout(location=6) flat out vec3 v_emissive;
layout(location=7) out float v_cfog;
layout(location=8) flat out vec4 v_flash;
layout(set=1,binding=0,std140) uniform Scene {
    mat4 view_proj;
    uvec4 draw;      // x: first instance (the Metal instance id does not include the draw's base instance)
    ClassicFog cfog; // zero but in a per-vertex distance fog's scene (docs/3d.md "Distance fog")
};
layout(set=0,binding=0,std430) readonly buffer Instances { float inst[]; };

void main() {
    uint at = (draw.x + uint(gl_InstanceIndex)) * 24u;
    vec3 c0 = vec3(inst[at], inst[at + 1u], inst[at + 2u]);
    vec3 c1 = vec3(inst[at + 3u], inst[at + 4u], inst[at + 5u]);
    vec3 c2 = vec3(inst[at + 6u], inst[at + 7u], inst[at + 8u]);
    vec3 t = vec3(inst[at + 9u], inst[at + 10u], inst[at + 11u]);
    vec4 tint = vec4(inst[at + 12u], inst[at + 13u], inst[at + 14u], inst[at + 15u]);
    vec3 world = mat3(c0, c1, c2) * a_position + t;
    // The inverse transpose of the upper 3x3, up to its determinant: the columns are the cross products of the others.
    vec3 n0 = cross(c1, c2);
    float flip = dot(c0, n0) < 0.0 ? -1.0 : 1.0;
    mat3 normal_matrix = mat3(n0, cross(c2, c0), cross(c0, c1)) * flip;
    v_world = world;
    v_normal = normal_matrix * a_normal.xyz;
    v_tangent = vec4(mat3(c0, c1, c2) * a_tangent.xyz, a_tangent.w);
    v_uv = a_uv;
    v_color = a_color * tint;
    v_override = vec2(inst[at + 16u], inst[at + 17u]);
    v_emissive = vec3(inst[at + 18u], inst[at + 19u], inst[at + 20u]);
    // The colour flash (Instance.flash): floats 22 and 23 hold 12 bits each of r, g and b, a as integers; zero is no flash.
    uint fa = uint(inst[at + 22u]);
    uint fb = uint(inst[at + 23u]);
    v_flash = vec4(float(fa >> 12u), float(fa & 4095u), float(fb >> 12u), float(fb & 4095u)) * (1.0 / 4095.0);
    v_cfog = cfog.mode.y > 0.5 ? classicFogFactor(cfog, world) : 0.0;
    gl_Position = view_proj * vec4(world, 1.0);
}
