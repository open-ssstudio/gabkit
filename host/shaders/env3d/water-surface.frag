#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"

layout(location=0) in vec2 v_uv;
layout(location=1) in vec3 v_world;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_map;
#ifdef FOG
layout(set=2,binding=1) uniform sampler3D t_fog;
#endif

layout(set=3,binding=0,std140) uniform WaterSurface {
    mat4 view_proj;
    vec4 rect;    // min x, min z, max x, max z
    vec4 tint;    // rgb: linear surface tint; w: output encoding
    vec4 surface; // x: water level, y: reversed-Z clip-depth bias
} water;

layout(set=3,binding=1,std140) uniform Classic {
    ClassicFog cfog;
};

#ifdef FOG
layout(set=3,binding=2,std140) uniform FogApply {
    vec4 fog_screen;
    vec4 fog_depth;
    vec4 fog_slice;
} fog;

vec4 fogAt() {
    float z = gl_FragCoord.z;
    float d = (fog.fog_depth.x - fog.fog_depth.y * z) / (fog.fog_depth.z * z - fog.fog_depth.w);
    float s = fog.fog_slice.x > 0.5
        ? (d - fog.fog_slice.y) * fog.fog_slice.z
        : log(max(d, fog.fog_slice.y) / fog.fog_slice.y) * fog.fog_slice.z;
    vec2 uv = (gl_FragCoord.xy - fog.fog_screen.xy) * fog.fog_screen.zw;
    vec4 volume = textureLod(t_fog, vec3(uv, clamp(s / fog.fog_slice.w, 0.0, 1.0)), 0.0);
    float amount = clamp(s * 2.0, 0.0, 1.0);
    return vec4(volume.rgb * amount, mix(1.0, volume.a, amount));
}
#endif

#include "water-shore.glsl"

vec3 encodeOutput(vec3 c) {
    if (cfog.mode.z > 1.5) return pow(max(c, vec3(0.0)), vec3(1.0 / 2.2));
    if (cfog.mode.z > 0.5) {
        c = clamp(c, 0.0, 1.0);
        vec3 lo = c * 12.92;
        vec3 hi = 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055;
        return mix(lo, hi, step(vec3(0.0031308), c));
    }
    return c;
}

void main() {
    float signed_distance = waterShoreDistance(v_uv);
    if (signed_distance <= 0.0) discard;
    vec3 color = water.tint.rgb;
#ifdef FOG
    {
        vec4 volume = fogAt();
        color = color * volume.a + volume.rgb;
    }
#endif
    if (cfog.color.w > 0.0) color = mix(color, cfog.color.rgb, classicFogFactor(cfog, v_world));
    out_color = vec4(encodeOutput(color), 1.0);
}
