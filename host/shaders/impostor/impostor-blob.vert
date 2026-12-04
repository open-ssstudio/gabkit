#version 450
#extension GL_GOOGLE_include_directive : require
// The enemy's shadow: a flat quad on the ground under it, shaded as a soft disc by impostor-blob.frag.
#include "impostor.glsl"
layout(location=0) out vec2 v_uv;
layout(location=1) flat out float v_strength;

void main() {
    uint corner = uint(gl_VertexIndex);
    vec2 c = vec2((corner & 1u) != 0u ? 1.0 : -1.0, (corner & 2u) != 0u ? 1.0 : -1.0);
    Enemy e = enemyAt(uint(gl_InstanceIndex));
    v_uv = c;
    // The shadow fades into the fog with the enemy.
    v_strength = blob.y * (1.0 - fogOf(e.pos));
    vec3 world = e.pos + vec3(c.x, 0.0, c.y) * (blob.x * e.scale) + vec3(0.0, blob.z, 0.0);
    gl_Position = view_proj * vec4(world, 1.0);
}
