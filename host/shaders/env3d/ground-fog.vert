#version 450
#extension GL_GOOGLE_include_directive : require
// Ground fog: the displaced grid, with no vertex input; the height is the fog's thickness over the flat ground (`look.y`). Two draws:
// indexed over (quads + 1)^2 unique vertices (`fwd.w` = 1: an index buffer of the scene's resolution, so a vertex is shaded about once)
// or, for a resolution without one, non-indexed with 6 vertices a quad (the quad and its corner from gl_VertexIndex). The mesh is
// centred on the player, snapped to a texel by the CPU. Without MOTION the vertex also computes the fog's smooth shape (the layer depth,
// the slope and the bank, four taps one texel apart) and the rasteriser interpolates it: the fragment makes no height-field noise taps. With a
// disturbance texture or carvers it sends the hills' thickness and the finished slope instead, and the fragment applies the carve per pixel.
layout(location=0) out vec3 v_world;
#ifdef MOTION
layout(location=1) out vec2 v_curl;
#else
layout(location=1) out vec4 v_shape; // x: layer depth, yz: its slope across a texel pair, w: uncut
layout(location=2) out float v_carved;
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
    vec3 bank;
    vec2 offset_a, offset_b, coverage_xz;
    float weight;
    vec3 world = vec3(xz.x, look.y + 0.02 + fogDepth(xz, v_curl, bank, offset_a, offset_b, weight, coverage_xz), xz.y);
#else
    vec3 world = vec3(xz.x, look.y + 0.02 + fogDepth(xz), xz.y);
    float e = grid.z / grid.w;
    if (pixelCarve()) {
        // Hills and carve apart: the slope is the finished shape's (fogDepth's four taps), the thickness the hills' alone.
        vec2 o0 = xz + vec2(e, 0.0);
        vec2 o1 = xz - vec2(e, 0.0);
        vec2 o2 = xz + vec2(0.0, e);
        vec2 o3 = xz - vec2(0.0, e);
        float h0 = baseDepth(o0);
        float h1 = baseDepth(o1);
        float h2 = baseDepth(o2);
        float h3 = baseDepth(o3);
        float d0 = h0 * clamp(1.0 - carveAt(o0), 0.0, 2.0) * DISC_EDGE_AT(o0);
        float d1 = h1 * clamp(1.0 - carveAt(o1), 0.0, 2.0) * DISC_EDGE_AT(o1);
        float d2 = h2 * clamp(1.0 - carveAt(o2), 0.0, 2.0) * DISC_EDGE_AT(o2);
        float d3 = h3 * clamp(1.0 - carveAt(o3), 0.0, 2.0) * DISC_EDGE_AT(o3);
        v_shape = vec4((h0 + h1 + h2 + h3) * 0.25, clamp(d0 - d1, -4.0 * e, 4.0 * e), clamp(d2 - d3, -4.0 * e, 4.0 * e), 0.0);
        v_carved = 0.0;
    } else {
        vec2 b0, b1, b2, b3;
        float d0 = fogDepth(xz + vec2(e, 0.0), b0);
        float d1 = fogDepth(xz - vec2(e, 0.0), b1);
        float d2 = fogDepth(xz + vec2(0.0, e), b2);
        float d3 = fogDepth(xz - vec2(0.0, e), b3);
        vec2 bank = (b0 + b1 + b2 + b3) * 0.25;
        v_shape = vec4((d0 + d1 + d2 + d3) * 0.25, clamp(d0 - d1, -4.0 * e, 4.0 * e), clamp(d2 - d3, -4.0 * e, 4.0 * e), bank.x);
        v_carved = bank.y;
    }
#endif
    v_world = world;
    gl_Position = view_proj * vec4(world, 1.0);
}
