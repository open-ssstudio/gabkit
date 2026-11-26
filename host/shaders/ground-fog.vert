#version 450
#extension GL_GOOGLE_include_directive : require
// Ground fog: the displaced grid. The index buffer is a grid of quads over the vertices' ids and the position comes from the id (no
// vertex buffer); the height is the fog's thickness over the flat ground (`look.y`). The mesh is centred on the player, snapped
// to a texel by the CPU.
layout(location=0) out vec3 v_world;
layout(set=0,binding=0) uniform sampler2D t_noise;
layout(set=0,binding=1) uniform sampler2D t_disturb;
#define GFOG_UBO_SET 1
#include "ground-fog.glsl"

void main() {
    uint side = uint(grid.w) + 1u;
    uint id = uint(gl_VertexIndex);
    vec2 cell = vec2(float(id % side), float(id / side));
    vec2 xz = grid.xy + (cell / grid.w - 0.5) * grid.z;
    // A small lift keeps a cleared surface from z-fighting with the ground.
    vec3 world = vec3(xz.x, look.y + 0.02 + fogDepth(xz), xz.y);
    v_world = world;
    gl_Position = view_proj * vec4(world, 1.0);
}
