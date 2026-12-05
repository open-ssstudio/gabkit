#version 450
#extension GL_GOOGLE_include_directive : require
// One pre-rendered enemy as an upright quad: no vertex data, four vertices a strip, instanced per enemy of a chunk. The quad stands in the world
// (it turns about Y to face the camera), is pushed toward the camera by a depth bias so its feet clear the ground, and is lit once per enemy here:
// by default for the camera-facing normal (BAKED: the flat `v_light` times the texel), or (NORMALMAP) as the sum of the lights and their mean
// direction, which the fragment shader dots with the baked normal.
#include "impostor.glsl"
layout(location=0) out vec2 v_uv;
// The second facing's coordinates, the weight of that facing (x, 0: one cell) and 1 when an emission map is bound (y).
layout(location=1) out vec2 v_uv2;
layout(location=2) flat out vec3 v_mix;
#ifdef NORMALMAP
layout(location=3) flat out vec3 v_colour;
layout(location=4) flat out vec3 v_dir;
layout(location=5) flat out vec3 v_tint;
layout(location=6) flat out vec4 v_flash;
layout(location=7) flat out vec4 v_fog;
#else
layout(location=3) flat out vec3 v_light;
layout(location=4) flat out vec4 v_flash;
layout(location=5) flat out vec4 v_fog;
#endif

void main() {
    uint corner = uint(gl_VertexIndex);
    float cx = (corner & 1u) != 0u ? 1.0 : -1.0;
    float cy = (corner & 2u) != 0u ? 1.0 : 0.0;
    Enemy e = enemyAt(uint(gl_InstanceIndex));
    vec3 b = towardCamera(e.pos);
    vec3 right = rightOf(b);
    Cells cells = cellsOf(e, b);
    vec2 corner_uv = vec2(cx * 0.5 + 0.5, 1.0 - cy);
    v_uv = (vec2(cells.a) + corner_uv) * sprite.zw;
    v_uv2 = (vec2(cells.b) + corner_uv) * sprite.zw;
    v_mix = vec3(cells.w, look.x, look.z);
    float y = mix(quad.y, quad.z, cy);
    vec3 world = e.pos + right * (cx * quad.x * e.scale) + vec3(0.0, y * e.scale, 0.0) + b * quad.w;
    gl_Position = view_proj * vec4(world, 1.0);
    vec3 centre = e.pos + vec3(0.0, look.y * e.scale, 0.0);
    vec3 colour;
    vec3 dir;
    gatherLights(centre, colour, dir);
    float fog = fogOf(centre);
#ifdef NORMALMAP
    v_colour = colour;
    v_dir = dir;
    v_tint = e.tint;
    v_flash = e.flash;
    v_fog = vec4(cfog.color.rgb, fog);
#else
    // The camera-facing normal, leaning up: what a camera-facing card of a person stands for on average.
    vec3 n = normalize(b + vec3(0.0, 0.5, 0.0));
    v_light = pow(max(irradiance(n, colour, dir) * e.tint, vec3(0.0)), vec3(look.z));
    // The flash colour is mixed in after the encoding here, so it takes the same exponent.
    v_flash = vec4(pow(e.flash.rgb, vec3(look.z)), e.flash.a);
    v_fog = vec4(pow(cfog.color.rgb, vec3(look.z)), fog);
#endif
}
