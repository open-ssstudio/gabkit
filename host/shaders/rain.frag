#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"
// Rain streaks and splashes (rain.vert, splash.vert): straight-alpha blended, depth tested, no depth write. `v_color.rgb` is the
// drop's lit linear radiance (HDR); the output is encoded like pbr.frag's (the target's encoding is `cfog.mode.z`). FOG applies the
// integrated volume the way the blended PBR variant does (colour * transmittance + in-scattered light), and the classic distance fog
// mixes in its colour, both on linear radiance before the encode.
layout(location=0) in vec2 v_uv;
layout(location=1) in vec4 v_color;
layout(location=2) in vec3 v_world;
layout(location=3) flat in float v_kind;
layout(location=0) out vec4 out_color;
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

vec3 linearToSrgb(vec3 c) {
    c = clamp(c, 0.0, 1.0);
    return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c));
}

void main() {
    float shape;
    if (v_kind < 0.5) {
        // A streak: soft across, fading toward its tail.
        // A streak is a pixel or two wide: a bright flat core (a bell would leave its centre at half strength) with soft sides.
        float across = clamp(2.0 * (1.0 - abs(v_uv.x)), 0.0, 1.0);
        shape = across * smoothstep(0.0, 1.0, v_uv.y);
    } else if (v_kind < 1.5) {
        // A ring: a band between 0.45 and 1 of the quad's half size.
        float r = length(v_uv);
        shape = smoothstep(0.45, 0.8, r) * (1.0 - smoothstep(0.8, 1.0, r));
    } else {
        // A droplet: a soft dot.
        float r2 = dot(v_uv, v_uv);
        shape = 1.0 - smoothstep(0.35, 1.0, r2);
    }
    float alpha = v_color.a * shape;
    if (alpha <= 0.0) discard;
    vec3 color = v_color.rgb;
#ifdef FOG
    {
        vec4 fg = fogAt();
        color = color * fg.a + fg.rgb;
    }
#endif
    if (cfog.color.w > 0.0) color = mix(color, cfog.color.rgb, classicFogFactor(cfog, v_world));
    if (cfog.mode.z > 1.5) color = pow(max(color, vec3(0.0)), vec3(1.0 / 2.2));
    else if (cfog.mode.z > 0.5) color = linearToSrgb(color);
    out_color = vec4(color, alpha);
}
