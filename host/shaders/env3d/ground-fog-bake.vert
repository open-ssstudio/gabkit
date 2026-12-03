#version 450
#extension GL_GOOGLE_include_directive : require
// Ground fog bake: one quad per visible tile (the tile list of ground-fog.vert), drawn into the part of the bake target that holds the visible tiles'
// rectangle. A tile is `fwd.w` quads of the grid a side, its column and row packed (x | z << 16); its corners are the grid's, so adjacent tiles share
// their edges. The fragment shader (ground-fog.frag, built with BAKE) takes its world position from gl_FragCoord.
#define GFOG_UBO_SET 1
#include "ground-fog-ubo.glsl"
layout(set=1,binding=1,std140) uniform Tiles { uvec4 tile_list[256]; };

const vec2 corners[6] = vec2[6](vec2(0.0, 0.0), vec2(1.0, 0.0), vec2(0.0, 1.0), vec2(1.0, 0.0), vec2(1.0, 1.0), vec2(0.0, 1.0));

void main() {
    uint res = uint(grid.w);
    uint tile = uint(fwd.w);
    uint instance = uint(gl_InstanceIndex);
    uint packed_tile = tile_list[instance >> 2u][instance & 3u];
    uvec2 cell = min(uvec2(packed_tile & 0xffffu, packed_tile >> 16u) * tile + uvec2(corners[gl_VertexIndex]) * tile, uvec2(res));
    vec2 xz = grid.xy + (vec2(cell) / grid.w - 0.5) * grid.z;
    // One texel wider all round: the margin the bilinear taps of the neighbouring tile's pixels need.
    vec2 texel = (xz - bake_rect.xy) / bake_map.x + (corners[gl_VertexIndex] * 2.0 - 1.0);
    // SDL GPU's clip space has Y up and gl_FragCoord has its origin at the top: row `texel.y` of the target is clip Y = 1 - 2 * texel.y / height.
    vec2 ndc = texel / bake_map.zw * 2.0 - 1.0;
    gl_Position = vec4(ndc.x, -ndc.y, 0.0, 1.0);
}
