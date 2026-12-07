#version 450
#extension GL_GOOGLE_include_directive : require
#include "material.glsl"
// A "burning" state drawn on the sprite itself, like a game's state shader: the sprite's own edge glows like embers and
// flickers. Four taps find the edge. Params: ink = ember colour (rgb) and strength (a); timing.x = seconds, timing.y = phase.
layout(set=3,binding=0,std140) uniform Params { vec4 ink; vec4 timing; };
void main() {
    vec4 c = materialSource();
    vec2 t = materialTexel();
    float inner = min(min(materialAlphaAt(t + vec2(2.0, 0.0)), materialAlphaAt(t - vec2(2.0, 0.0))),
                      min(materialAlphaAt(t + vec2(0.0, 2.0)), materialAlphaAt(t - vec2(0.0, 2.0))));
    float edge = clamp(1.0 - inner, 0.0, 1.0);
    float flick = 0.5 + 0.5 * sin(timing.x * 7.0 + timing.y + t.x * 0.9 + t.y * 1.3);
    c.rgb += ink.rgb * (edge * (0.55 + 0.45 * flick) * ink.a) * c.a;
    pixel = materialResult(c);
}
