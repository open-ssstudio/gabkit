#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"
// Sprite pixels are display colours and are not lit. Default: alpha test at 0.5 with alpha 1 written (opaque, depth
// written); BLEND: straight alpha for the sorted blend phase (no depth write). FOG applies the integrated fog volume
// (pbr.frag's `fogAt`, docs/3d.md "Volumetric fog"), which is linear radiance: the display colour is decoded with gamma 2.2,
// fogged, and encoded again.
layout(location=0) in vec2 v_uv;
layout(location=1) in vec4 v_color;
layout(location=2) in vec3 v_world;
layout(location=3) in float v_cfog;
layout(location=4) flat in vec4 v_flash;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_sprite;
// The classic distance fog (classic-fog.glsl), the only block of the plain variants.
layout(set=3,binding=0,std140) uniform Classic {
    ClassicFog cfog;
};
#ifdef FOG
layout(set=2,binding=1) uniform sampler3D t_fog;
layout(set=3,binding=1,std140) uniform FogApply {
    vec4 fog_screen; // xy: the viewport origin in target pixels, zw: 1 / its size
    vec4 fog_depth;  // view depth d of a fragment with depth z: d = (x - y * z) / (z' * z - w), x, y, z', w = fog_depth
    vec4 fog_slice;  // x: 1 when orthographic, y: the volume's near depth, z: slice scale, w: N
};

vec4 fogAt() {
    float z = gl_FragCoord.z;
    float d = (fog_depth.x - fog_depth.y * z) / (fog_depth.z * z - fog_depth.w);
    float s = fog_slice.x > 0.5 ? (d - fog_slice.y) * fog_slice.z : log(max(d, fog_slice.y) / fog_slice.y) * fog_slice.z;
    vec2 uv = (gl_FragCoord.xy - fog_screen.xy) * fog_screen.zw;
    vec4 v = textureLod(t_fog, vec3(uv, clamp(s / fog_slice.w, 0.0, 1.0)), 0.0);
    float f = clamp(s * 2.0, 0.0, 1.0);
    return vec4(v.rgb * f, mix(1.0, v.a, f));
}
#endif

void main() {
    vec4 c = texture(t_sprite, v_uv) * v_color;
#if defined(BLEND)
    out_color = c;
#else
    if (c.a < 0.5) discard;
    out_color = vec4(c.rgb, 1.0);
#endif
    // The colour flash (Billboard.flash): the display colour mixed toward the flash colour, after the alpha test and before the fogs. A zero
    // amount skips it, so the output is untouched.
    if (v_flash.a > 0.0) out_color.rgb = mix(out_color.rgb, v_flash.rgb, v_flash.a);
#ifdef FOG
    vec4 fg = fogAt();
    out_color.rgb = pow(max(pow(out_color.rgb, vec3(2.2)) * fg.a + fg.rgb, vec3(0.0)), vec3(1.0 / 2.2));
#endif
    // The classic distance fog, last. The sprite is a display colour: it is decoded the way the target's mesh output is encoded
    // (sRGB, or gamma 2.2 on an HDR target), mixed with the linear fog colour and encoded again, so a fully fogged sprite is the
    // same colour as a fully fogged mesh and the cleared background. Alpha stays.
    if (cfog.color.w > 0.0) {
        float cf = cfog.mode.y > 0.5 ? v_cfog : classicFogFactor(cfog, v_world);
        vec3 c = out_color.rgb;
        if (cfog.mode.z > 1.5) {
            c = pow(mix(pow(c, vec3(2.2)), cfog.color.rgb, cf), vec3(1.0 / 2.2));
        } else if (cfog.mode.z > 0.5) {
            vec3 lin = mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(0.04045, c));
            lin = clamp(mix(lin, cfog.color.rgb, cf), 0.0, 1.0);
            c = mix(lin * 12.92, 1.055 * pow(lin, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, lin));
        } else {
            c = mix(c, cfog.color.rgb, cf);
        }
        out_color.rgb = c;
    }
}
