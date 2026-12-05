#version 450
// The enemy's texel, alpha tested at 0.5 (opaque, depth written). The colour texture holds the display-encoded albedo (gamma 2.2) and
// the coverage. BAKED: the colour times the enemy's flat light, already encoded. NORMALMAP: the baked view-space normal is turned into the
// world with the camera's axes and lit with the enemy's light sum, then encoded like the scene's output (misc.x).
// With a blend weight (v_mix.x) the texel is the mix of two facings, weighted by their coverage so an empty texel adds no colour. With an
// emission map (v_mix.y) the glow is added after the lighting, so it is not dimmed at night; the flash and the fog still cover it. The flat
// path adds it in linear light like the normal-map path, and v_mix.z is the output exponent it encodes with.
layout(location=0) in vec2 v_uv;
layout(location=1) in vec2 v_uv2;
layout(location=2) flat in vec3 v_mix;
#ifdef NORMALMAP
layout(location=3) flat in vec3 v_colour;
layout(location=4) flat in vec3 v_dir;
layout(location=5) flat in vec3 v_tint;
layout(location=6) flat in vec4 v_flash;
layout(location=7) flat in vec4 v_fog;
#else
layout(location=3) flat in vec3 v_light;
layout(location=4) flat in vec4 v_flash;
layout(location=5) flat in vec4 v_fog;
#endif
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_color;
#ifdef NORMALMAP
layout(set=2,binding=1) uniform sampler2D t_normal;
layout(set=2,binding=2) uniform sampler2D t_emission;
#else
layout(set=2,binding=1) uniform sampler2D t_emission;
#endif
#ifdef NORMALMAP
layout(set=3,binding=0,std140) uniform Shade {
    vec4 right;     // the camera's axes in the world: right, view up, back (towards the camera)
    vec4 up;
    vec4 back;
    vec4 sun_dir;
    vec4 sun_color;
    vec4 sky;
    vec4 ground;
    vec4 misc;      // x: the output encoding (0 linear, 1 sRGB, 2 gamma 2.2)
};
#endif

void main() {
    vec4 c = texture(t_color, v_uv);
    float wb = v_mix.x;
    vec4 c2 = wb > 0.0 ? texture(t_color, v_uv2) : c;
    float wa = (1.0 - wb) * c.a;
    float wc = wb * c2.a;
    float inv = 1.0 / max(wa + wc, 1e-4);
    if (mix(c.a, c2.a, wb) < 0.5) discard;
    vec3 albedo = wb > 0.0 ? (c.rgb * wa + c2.rgb * wc) * inv : c.rgb;
    vec3 glow = vec3(0.0);
    if (v_mix.y > 0.5) {
        glow = texture(t_emission, v_uv).rgb;
        if (wb > 0.0) glow = (glow * wa + texture(t_emission, v_uv2).rgb * wc) * inv;
    }
#ifdef NORMALMAP
    vec3 nv = texture(t_normal, v_uv).xyz * 2.0 - 1.0;
    if (wb > 0.0) nv = (nv * wa + (texture(t_normal, v_uv2).xyz * 2.0 - 1.0) * wc) * inv;
    vec3 n = normalize(right.xyz * nv.x + up.xyz * nv.y + back.xyz * nv.z);
    vec3 sum = mix(ground.rgb, sky.rgb, n.y * 0.5 + 0.5);
    if (sun_dir.w > 0.5) sum += sun_color.rgb * clamp(dot(n, sun_dir.xyz), 0.0, 1.0);
    sum += v_colour * clamp(dot(n, v_dir) + 0.4 * (1.0 - length(v_dir)), 0.0, 1.0);
    vec3 lin = pow(albedo, vec3(2.2)) * v_tint * sum;
    if (v_mix.y > 0.5) lin += pow(glow, vec3(2.2));
    // The colour flash (Impostor.flash): mixed toward the flash colour after the lighting, as the mesh shaders do. Zero skips it.
    if (v_flash.a > 0.0) lin = mix(lin, v_flash.rgb, v_flash.a);
    // The distance fog (v_fog: its colour and this enemy's amount), after the flash as pbr.frag does it.
    if (v_fog.a > 0.0) lin = mix(lin, v_fog.rgb, v_fog.a);
    out_color = vec4(misc.x > 0.5 ? pow(max(lin, vec3(0.0)), vec3(1.0 / 2.2)) : lin, 1.0);
#else
    out_color = vec4(albedo * v_light, 1.0);
    if (v_mix.y > 0.5) {
        vec3 lin = pow(albedo, vec3(2.2)) * pow(v_light, vec3(1.0 / v_mix.z)) + pow(glow, vec3(2.2));
        out_color.rgb = pow(lin, vec3(v_mix.z));
    }
    if (v_flash.a > 0.0) out_color.rgb = mix(out_color.rgb, v_flash.rgb, v_flash.a);
    if (v_fog.a > 0.0) out_color.rgb = mix(out_color.rgb, v_fog.rgb, v_fog.a);
#endif
}
