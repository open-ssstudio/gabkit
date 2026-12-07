#version 450
#extension GL_GOOGLE_include_directive : require
#include "material.glsl"
// A shell around the sprite's rim in three segments, one going out per hit soaked. Params: ink = shell colour (a: strength);
// shell.x = hits left (0 to 3), shell.y = seconds, shell.z = phase.
layout(set=3,binding=0,std140) uniform Params { vec4 ink; vec4 shell; };
void main() {
    vec4 c = materialSource();
    vec2 t = materialTexel();
    vec2 mid = (region.xy + region.zw) * 0.5;
    vec2 half_size = (region.zw - region.xy) * 0.5;
    vec2 p = (t - mid) / half_size;
    float rim = smoothstep(0.62, 0.9, max(abs(p.x), abs(p.y)));
    float segment = floor((atan(p.y, p.x) + 3.14159265) / 2.0943951);
    float on = step(segment + 0.5, shell.x);
    float shimmer = 0.6 + 0.4 * sin(shell.y * 5.0 + shell.z + atan(p.y, p.x) * 3.0);
    c.rgb = mix(c.rgb, ink.rgb, rim * on * shimmer * ink.a);
    pixel = materialResult(c);
}
