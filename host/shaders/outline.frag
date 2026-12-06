#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"
// Flat colour of the outline and see-through silhouette passes (docs/3d.md "Outline and see-through silhouette"). The colour is
// linear and comes from the instance record through the vertex stage; the classic distance fog mixes it like pbr.frag does (the
// volumetric fog is not applied); the output is encoded as pbr.frag encodes it.
layout(location=0) flat in mediump vec4 v_color;
layout(location=1) in vec3 v_world;
layout(location=0) out vec4 out_color;
// The first fields of the unlit scene block (set 3, binding 0): the classic fog follows them, as in pbr.frag without LIGHTS.
layout(set=3,binding=0,std140) uniform Scene {
    vec4 sun_dir;
    vec4 sun_color;
    vec4 sky;
    vec4 ground;
    vec4 camera;
    vec4 misc;       // x: 1 encodes the output as sRGB, 2 as unclamped gamma 2.2
    ClassicFog cfog;
};

vec3 linearToSrgb(vec3 c) {
    c = clamp(c, 0.0, 1.0);
    return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c));
}

void main() {
    vec3 color = v_color.rgb;
    if (cfog.color.w > 0.0) color = mix(color, cfog.color.rgb, classicFogFactor(cfog, v_world));
    if (misc.x > 1.5) color = pow(max(color, vec3(0.0)), vec3(1.0 / 2.2));
    else if (misc.x > 0.5) color = linearToSrgb(color);
    out_color = vec4(color, v_color.a);
}
