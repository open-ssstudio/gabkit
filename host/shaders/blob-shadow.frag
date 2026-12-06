#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"
// A blob shadow (docs/3d.md "Blob shadows"): black with an alpha that is a soft ellipse, blended over the colour pass. The blend multiplies the
// ground by 1 - alpha, so the shadow keeps the ground's texture and hue. FOG thins it by the integrated fog volume's transmittance (pbr.frag's
// `fogAt`): a shadow is darkness on the ground, so only the fog's attenuation of the ground applies, not its in-scattered light.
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

float fogTransmittance() {
    float z = gl_FragCoord.z;
    float d = (fog_depth.x - fog_depth.y * z) / (fog_depth.z * z - fog_depth.w);
    float s = fog_slice.x > 0.5 ? (d - fog_slice.y) * fog_slice.z : log(max(d, fog_slice.y) / fog_slice.y) * fog_slice.z;
    vec2 uv = (gl_FragCoord.xy - fog_screen.xy) * fog_screen.zw;
    vec4 v = textureLod(t_fog, vec3(uv, clamp(s / fog_slice.w, 0.0, 1.0)), 0.0);
    return mix(1.0, v.a, clamp(s * 2.0, 0.0, 1.0));
}
#endif

void main() {
    // The edge: full inside `1 - softness` of the radius, a smoothstep down to nothing at the rim. A hard edge (softness 0) keeps a pixel of blur.
    float d = length(v_uv);
    float t = clamp((1.0 - d) / max(v_shape.y, 0.02), 0.0, 1.0);
    float a = v_shape.x * t * t * (3.0 - 2.0 * t);
#ifdef FOG
    a *= fogTransmittance();
#endif
    if (cfog.color.w > 0.0) a *= 1.0 - (cfog.mode.y > 0.5 ? v_cfog : classicFogFactor(cfog, v_world));
    out_color = vec4(0.0, 0.0, 0.0, a);
}
