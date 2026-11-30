#version 450
#extension GL_GOOGLE_include_directive : require
#include "material.glsl"
// The material of `example/shader_live.zig`: edit it while the example runs and the checker follows. Replaces the sprite's colour with a two-colour checker of `cell` texels,
// keeping its alpha. Params: a = colour one, b = colour two, c.x = cell size in texels.
layout(set=3,binding=0,std140) uniform Params { vec4 a; vec4 b; vec4 cell; };
void main() {
    vec4 c = materialSource();
    vec2 local = floor((materialTexel() - region.xy) / cell.x);
    vec4 fill = mod(local.x + local.y, 2.0) < 0.5 ? a : b;
    c.rgb = fill.rgb * c.a;
    pixel = materialResult(c);
}
