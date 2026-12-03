#version 450
#extension GL_GOOGLE_include_directive : require
// Ground fog: the displaced grid, with no vertex input; the height is the fog's thickness over the flat ground (`look.y`). The CPU culls the grid
// to the tiles that touch the camera's view and the disc, and one instanced indexed draw shades them: an instance is a tile of `fwd.w` quads a side,
// its column and row packed (x | z << 16) in the tile list, and gl_VertexIndex a vertex of the shared tile index buffer. A tile's cell is its
// column and row times `fwd.w` plus the vertex's, clamped to the grid (`grid.w` quads) so a tile past the grid's edge collapses onto it; the
// position is computed from the integer cell as for the whole grid, so adjacent tiles share their edge vertices to the bit. The mesh is
// centred on the player, snapped to a texel by the CPU. Without MOTION the vertex also computes the fog's smooth shape (the layer depth,
// the slope and the bank, four taps one texel apart) and the rasteriser interpolates it: the fragment makes no height-field noise taps. With a
// disturbance texture or carvers the layer depth is sent without the carve, and the fragment applies the carve per pixel.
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
// The visible tiles, four to a uvec4: a grid of 512 quads is 32 x 32 tiles of 16, 1024 tiles in 4096 bytes (`fog_max_tiles` in ground_fog.zig asserts the two, and
// the size against SDL Vulkan's `MAX_UBO_SECTION_SIZE`; `draw` always pushes the whole block).
layout(set=1,binding=1,std140) uniform Tiles { uvec4 tile_list[256]; };

void main() {
    uint res = uint(grid.w);
    uint tile = uint(fwd.w);
    uint instance = uint(gl_InstanceIndex);
    uint packed_tile = tile_list[instance >> 2u][instance & 3u];
    uint id = uint(gl_VertexIndex);
    uint side = tile + 1u;
    vec2 cell = vec2(float(min((packed_tile & 0xffffu) * tile + id % side, res)), float(min((packed_tile >> 16u) * tile + id / side, res)));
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
    vec2 b0, b1, b2, b3;
    float u0, u1, u2, u3;
    float d0 = fogDepth(xz + vec2(e, 0.0), b0, u0);
    float d1 = fogDepth(xz - vec2(e, 0.0), b1, u1);
    float d2 = fogDepth(xz + vec2(0.0, e), b2, u2);
    float d3 = fogDepth(xz - vec2(0.0, e), b3, u3);
    vec2 bank = (b0 + b1 + b2 + b3) * 0.25;
    // With a carve applied per pixel the layer depth and the bank's uncut share are sent without it (the disc's edge stays here); the slope
    // stays the finished shape's.
    float layer = (d0 + d1 + d2 + d3) * 0.25;
    if (pixelCarve()) {
        layer = (u0 + u1 + u2 + u3) * 0.25;
        bank.x = (DISC_EDGE_AT(xz + vec2(e, 0.0)) + DISC_EDGE_AT(xz - vec2(e, 0.0)) + DISC_EDGE_AT(xz + vec2(0.0, e)) + DISC_EDGE_AT(xz - vec2(0.0, e))) * 0.25;
    }
    v_shape = vec4(layer, clamp(d0 - d1, -4.0 * e, 4.0 * e), clamp(d2 - d3, -4.0 * e, 4.0 * e), bank.x);
    v_carved = bank.y;
#endif
    v_world = world;
    gl_Position = view_proj * vec4(world, 1.0);
}
