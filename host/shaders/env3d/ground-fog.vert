#version 450
#extension GL_GOOGLE_include_directive : require
// Ground fog: the displaced grid, with no vertex input; the height is the fog's thickness over the flat ground (`look.y`). Two draws:
// indexed over (quads + 1)^2 unique vertices (`fwd.w` = 1: an index buffer of the scene's resolution, so a vertex is shaded about once)
// or, for a resolution without one, non-indexed with 6 vertices a quad (the quad and its corner from gl_VertexIndex). The mesh is
// centred on the player, snapped to a texel by the CPU.
layout(location=0) out vec3 v_world;
#ifdef MOTION
layout(location=1) out vec2 v_curl;
layout(location=2) out vec2 v_amount_back;
#endif
layout(set=0,binding=0) uniform sampler2D t_noise;
layout(set=0,binding=1) uniform sampler2D t_disturb;
#define GFOG_UBO_SET 1
#include "ground-fog.glsl"

void main() {
    uint res = uint(grid.w);
    uint id = uint(gl_VertexIndex);
    vec2 cell;
    if (fwd.w > 0.5) {
        uint side = res + 1u;
        cell = vec2(float(id % side), float(id / side));
    } else {
        uint quad = id / 6u;
        uint corner = id % 6u;
        // (0,0) (0,1) (1,0) (1,0) (0,1) (1,1): a cell's corners as (x, z).
        uint cx = (corner == 2u || corner == 3u || corner == 5u) ? 1u : 0u;
        uint cz = (corner == 1u || corner == 4u || corner == 5u) ? 1u : 0u;
        cell = vec2(float(quad % res + cx), float(quad / res + cz));
    }
    vec2 xz = grid.xy + (cell / grid.w - 0.5) * grid.z;
    // A small lift keeps a cleared surface from z-fighting with the ground.
#ifdef MOTION
    v_curl = fx_motion.x > 0.0 ? idleCurl(xz) : vec2(0.0);
    v_amount_back = vec2(0.0);
    if (motionNormalMeshSamples()) {
        vec2 dx = vec2(min_normal_step, 0.0);
        v_amount_back = vec2(sampleMotionAmount(xz - dx), sampleMotionAmount(xz - dx.yx));
    }
    vec3 bank;
    vec2 offset_a, offset_b, coverage_xz;
    float weight;
    vec3 world = vec3(xz.x, look.y + 0.02 + fogDepth(xz, v_curl, bank, offset_a, offset_b, weight, coverage_xz), xz.y);
#else
    vec3 world = vec3(xz.x, look.y + 0.02 + fogDepth(xz), xz.y);
#endif
    v_world = world;
    gl_Position = view_proj * vec4(world, 1.0);
}
