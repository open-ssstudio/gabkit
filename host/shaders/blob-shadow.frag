#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"
// A blob shadow (docs/3d.md "Blob shadows"): an alpha that is a soft ellipse, blended over the colour pass, so the ground keeps its texture and hue
// and is multiplied by 1 - alpha. A shadow darkens the lit ground, not the fog in front of it, and the framebuffer holds the fogged ground, so the
// colour is the fog's own part, `fogLight`: the blend `dst * (1 - a) + fogLight * a` then leaves the fog's in-scattered light at full strength and
// darkens only the ground seen through it. With no fog `fogLight` is black. FOG adds the integrated fog volume's in-scatter (pbr.frag's `fogAt`),
// the classic distance fog mixes toward its colour, in the order pbr.frag applies them.
layout(location=0) in vec2 v_uv;
layout(location=1) in vec2 v_shape;
layout(location=2) in vec3 v_world;
layout(location=3) in float v_cfog;
layout(location=0) out vec4 out_color;
// The classic distance fog (classic-fog.glsl), the only block of the plain variant.
layout(set=3,binding=0,std140) uniform Classic {
    ClassicFog cfog;
};
#ifdef FOG
layout(set=2,binding=0) uniform sampler3D t_fog;
layout(set=3,binding=1,std140) uniform FogApply {
    vec4 fog_screen; // xy: the viewport origin in target pixels, zw: 1 / its size
    vec4 fog_depth;  // view depth d of a fragment with depth z: d = (x - y * z) / (z' * z - w), x, y, z', w = fog_depth
    vec4 fog_slice;  // x: 1 when orthographic, y: the volume's near depth, z: slice scale, w: N
};

vec3 fogInScatter() {
    float z = gl_FragCoord.z;
    float d = (fog_depth.x - fog_depth.y * z) / (fog_depth.z * z - fog_depth.w);
    float s = fog_slice.x > 0.5 ? (d - fog_slice.y) * fog_slice.z : log(max(d, fog_slice.y) / fog_slice.y) * fog_slice.z;
    vec2 uv = (gl_FragCoord.xy - fog_screen.xy) * fog_screen.zw;
    vec4 v = textureLod(t_fog, vec3(uv, clamp(s / fog_slice.w, 0.0, 1.0)), 0.0);
    return v.rgb * clamp(s * 2.0, 0.0, 1.0);
}
#endif

void main() {
    // The edge: full inside `1 - softness` of the radius, a smoothstep down to nothing at the rim. A hard edge (softness 0) keeps 2 % of the
    // radius of blur.
    float d = length(v_uv);
    float t = clamp((1.0 - d) / max(v_shape.y, 0.02), 0.0, 1.0);
    float a = v_shape.x * t * t * (3.0 - 2.0 * t);
    vec3 fogLight = vec3(0.0);
#ifdef FOG
    fogLight = fogInScatter();
#endif
    if (cfog.color.w > 0.0) {
        float cf = cfog.mode.y > 0.5 ? v_cfog : classicFogFactor(cfog, v_world);
        fogLight = mix(fogLight, cfog.color.rgb, cf);
    }
    // The fog light is linear radiance: encode it the way the target's mesh output is (classic-fog.glsl `mode.z`), as billboard.frag does.
    if (cfog.mode.z > 1.5) {
        fogLight = pow(max(fogLight, vec3(0.0)), vec3(1.0 / 2.2));
    } else if (cfog.mode.z > 0.5) {
        vec3 l = clamp(fogLight, 0.0, 1.0);
        fogLight = mix(l * 12.92, 1.055 * pow(l, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, l));
    }
    out_color = vec4(fogLight, a);
}
