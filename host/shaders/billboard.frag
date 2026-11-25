#version 450
// Sprite pixels are display colours and are not lit. Default: alpha test at 0.5 with alpha 1 written (opaque, depth
// written); BLEND: straight alpha for the sorted blend phase (no depth write). FOG applies the integrated fog volume
// (pbr.frag's `fogAt`, docs/3d.md "Volumetric fog"), which is linear radiance: the display colour is decoded with gamma 2.2,
// fogged, and encoded again.
layout(location=0) in vec2 v_uv;
layout(location=1) in vec4 v_color;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_sprite;
#ifdef FOG
layout(set=2,binding=1) uniform sampler3D t_fog;
layout(set=3,binding=0,std140) uniform FogApply {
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
#ifdef FOG
    vec4 fg = fogAt();
    out_color.rgb = pow(max(pow(out_color.rgb, vec3(2.2)) * fg.a + fg.rgb, vec3(0.0)), vec3(1.0 / 2.2));
#endif
}
