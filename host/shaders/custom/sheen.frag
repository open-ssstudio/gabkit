#version 450
#extension GL_GOOGLE_include_directive : require
#include "material.glsl"
// A sheen: a soft slanted band of light that sweeps across the whole node as `phase` runs from 0 to 1. It reads the node's
// position from `region`, so it crosses a nine-slice, a tiled strip, a fill or a line of text once, not once per cell or
// glyph (docs/host.md, "Materials on UI nodes"). Params: tint (rgb, a is the strength), phase, width (the band's half
// width, in node widths), slant (how far the band leans: x per unit of y).
layout(set=3,binding=0,std140) uniform Params { vec4 tint; float phase; float width; float slant; };
void main() {
    vec4 c = materialSource();
    vec2 uv = (materialTexel() - region.xy) / max(region.zw - region.xy, vec2(1e-6));
    float x = uv.x + (1.0 - uv.y) * slant;
    float centre = mix(-width, 1.0 + slant + width, phase);
    float band = 1.0 - smoothstep(0.0, max(width, 1e-4), abs(x - centre));
    // Light added inside the shape only, never past full brightness.
    c.rgb = min(c.rgb + tint.rgb * (tint.a * band * c.a), vec3(c.a));
    pixel = materialResult(c);
}
