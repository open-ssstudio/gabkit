#version 450
#extension GL_GOOGLE_include_directive : require
#include "material.glsl"
// A consumer-owned sprite material: every second texel row of the sprite takes `tint`. Params: tint (rgb).
layout(set=3,binding=0,std140) uniform Params { vec4 tint; };
void main() {
    vec4 c = materialSource();
    float row = floor(materialTexel().y - region.y);
    c.rgb = mix(c.rgb, tint.rgb * c.a, mod(row, 2.0) < 0.5 ? 1.0 : 0.0);
    pixel = materialResult(c);
}
